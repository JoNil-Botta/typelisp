;# Exercise the common registry, close handoff and Linux poll ABI without a kernel socket.
(import stdlib.net)
(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)
(import stdlib.local_ipc_slots as slots)
(import stdlib.byte_buf)
(import stdlib.test)
(import stdlib.io)

(define closes : i64
  0)
(define polls : i64
  0)
(define closing-token : i64
  -1)

(define (now [_ctx : i64]) : i64
  5)

(define api : net.NetAdapter
  (net.NetAdapter 0 now linux.unsupported))

(define (request [op : net.NetOperation]) : net.NetRequest
  (let
    [req (net.request op (net.Datagram) closing-token)]
    (set! req.limits (net.default-limits))
    req))

(define (call [req : net.NetRequest]) : net.NetReply
  (api.dispatch 0 req (byte_buf.new)))

(unsafe
  (define (invoke
    [nr : i64]
    [a : i64]
    [b : i64]
    [c : i64]
    [_d : i64]
    [_e : i64]
    [_f : i64]) : i64
    (cond
      [(= nr 41)
        (test.assert-i64-eq b 526338 "atomic datagram flags")
        17]
      [(= nr 49) 0]
      [(= nr 7)
        (let
          [ptr
            (unsafe
              (int->ptr (cast a : u64) : (MutPtr sys.LinuxPollFd)))]
          [p
            (unsafe
              (ptr-read ptr))]
          (test.assert-i64-eq b 1 "one pollfd")
          (test.assert-i64-eq c 7 "finite slice")
          (test.assert-i64-eq (cast p.revents : i64) 0 "fresh scratch")
          (test.assert-i64-eq (cast p.fd : i64) 17 "leased descriptor")
          (test.assert-i64-eq (cast p.events : i64) 1 "read interest")
          (+= polls 1)
          (if (= polls 1)
            (begin
              (unsafe
                (ptr-write! ptr (sys.LinuxPollFd 18 2 32)))
              -4)
            (begin
              (test.assert-i64-eq
                (call (request (net.Close))).calls
                0
                "revoke during poll")
              (test.assert-i64-eq
                (call (request (net.LocalAddress))).calls
                0
                "revocation visible")
              (test.assert-i64-eq closes 0 "lease keeps fd open")
              (unsafe
                (ptr-write! ptr (sys.LinuxPollFd 17 1 16)))
              1)))]
      [(= nr 3)
        (test.assert-i64-eq a 17 "owned descriptor")
        (+= closes 1)
        -4]
      [else (io.panic "unexpected syscall")])))

(unsafe
  (define (backend) : sys.Host
    (sys.Host
      (sys.Injected
        (lambda ([n : i64]
          [a : i64]
          [b : i64]
          [c : i64]
          [d : i64]
          [e : i64]
          [f : i64]) : i64
          (unsafe
            (invoke n a b c d e f))))
      now)))

(define (wait-handoff) : unit
  (set!
    api
    (unsafe
      (linux.adapter-with-host (backend))))
  (match (call (request (net.Create))).step
    [(Created token) (set! closing-token token)]
    [_ (io.panic "create")])
  (let
    [wait (request (net.WaitRead))]
    (set! wait.value 7)
    (test.assert-true
      (match (call wait).step
        [(Interrupt) true]
        [_ false])
      "dirty failed poll retries")
    (test.assert-true
      (match (call wait).step
        [(Complete) true]
        [_ false])
      "hangup wakes")
    (test.assert-i64-eq closes 1 "last lease closes once")
    (test.assert-i64-eq (call (request (net.Close))).calls 0 "repeated close")))

(define (shared-leases) : unit
  (let
    [table (slots.make-table 1)]
    [slot
      (unsafe
        (slots.slot-reserve! (& table)))]
    [token
      (unsafe
        (slots.slot-publish! (& table) slot))]
    (test.assert-i64-eq
      (unsafe
        (slots.lease-acquire (& table) token false))
      slot
      "first shared lease")
    (test.assert-i64-eq
      (unsafe
        (slots.lease-acquire (& table) token false))
      slot
      "second shared lease")
    (test.assert-i64-eq
      (unsafe
        (slots.lease-acquire (& table) token true))
      slots.lease-busy
      "exclusive contention")
    (test.assert-i64-eq
      (unsafe
        (slots.token-close! (& table) token))
      slots.close-deferred
      "revoke")
    (test.assert-true
      (not
        (unsafe
          (slots.lease-release! (& table) slot)))
      "one lease remains")
    (test.assert-i64-eq
      (unsafe
        (slots.lease-acquire (& table) token false))
      slots.lease-stale
      "revoked")
    (test.assert-true
      (unsafe
        (slots.lease-release! (& table) slot))
      "last release claims close")
    (unsafe
      (slots.slot-free! (& table) slot))
    (let
      [next
        (unsafe
          (slots.slot-reserve! (& table)))]
      [fresh
        (unsafe
          (slots.slot-publish! (& table) next))]
      (test.assert-i64-eq next slot "same slot")
      (test.assert-true (!= fresh token) "fresh generation")
      (test.assert-i64-eq
        (unsafe
          (slots.token-close! (& table) token))
        slots.close-stale
        "old close")
      (test.assert-i64-eq
        (unsafe
          (slots.token-close! (& table) fresh))
        next
        "new close")
      (unsafe
        (slots.slot-free! (& table) next)))))

;: Exercise the same unavailable and invalid-fd cases for all three atomic operations.
(define expected-nr : i64
  0)
(define descriptor-result : i64
  0)
(define syscall-count : i64
  0)

(define (atomic-host
  [nr : i64]
  [a : i64]
  [b : i64]
  [_c : i64]
  [d : i64]
  [_e : i64]
  [_f : i64]) : i64
  (+= syscall-count 1)
  (if (= nr 3)
    (begin
      (test.assert-i64-eq expected-nr 288 "accept rollback")
      (test.assert-i64-eq
        a
        descriptor-result
        "only unpublished child is closed")
      0)
    (begin
      (test.assert-i64-eq nr expected-nr "atomic operation")
      (cond
        [(= nr 41) (test.assert-i64-eq b 526338 "socket flags")]
        [(= nr 288) (test.assert-i64-eq d 526336 "accept flags")]
        [(= nr 72) (test.assert-i64-eq b 1030 "F_DUPFD_CLOEXEC")]
        [else (io.panic "unexpected atomic operation")])
      descriptor-result)))

(define (atomic-operation [nr : i64] [raw : i64] [calls : i64]) : net.NetStep
  (set! expected-nr nr)
  (set! descriptor-result raw)
  (set! syscall-count 0)
  (let
    [backend (sys.Host (sys.Injected atomic-host) now)]
    [table (slots.make-table 3)]
    [create (request (net.Create))]
    [buffer (byte_buf.new)]
    [step
      (cond
        [(= nr 41)
          (unsafe
            (linux.create backend (& table) create (byte_buf.new))).step]
        [(= nr 72)
          (unsafe
            (linux.live-operation
              backend
              (& table)
              17
              4
              (request (net.Duplicate))
              (&mut buffer)))]
        [else
          (unsafe
            (sys.accept-child backend 17 4))])]
    (test.assert-i64-eq syscall-count calls "exact rollback count")
    step))

(define (atomic-cases [nr : i64]) : unit
  (let
    [code : i64 22]
    (while (<= code 38)
      (test.assert-true
        (match (atomic-operation nr (- 0 code) 1)
          [(Failed failure)
            (and
              (= failure.code code)
              (match failure.kind
                [(Unavailable) true]
                [_ false]))]
          [_ false])
        "missing atomic capability")
      (+= code 16)))
  (test.assert-true
    (match (atomic-operation nr 2147483648 1)
      [(Failed failure)
        (match failure.kind
          [(AdapterCorrupt) true]
          [_ false])]
      [_ false])
    "impossible fd is never closed"))

(defenum PendingFault
  (InvalidPollFd)
  (InvalidOptionFd)
  (StoredError))

(define rollback-count : i64
  0)

(define (pending-failure [fault : PendingFault]) : unit
  (set! rollback-count 0)
  (let
    [table (slots.make-table 3)]
    [req (net.request (net.Create) (net.Stream) -1)]
    (set! req.limits (net.default-limits))
    (let
      [backend
        (sys.Host
          (sys.Injected
            (lambda ([nr : i64]
              [a : i64]
              [_b : i64]
              [ms : i64]
              [value : i64]
              [_e : i64]
              [_f : i64]) : i64
              (cond
                [(= nr 41) 17]
                [(= nr 42) -115]
                [(= nr 7)
                  (test.assert-i64-eq ms 100 "pending connect bounded poll")
                  (unsafe
                    (ptr-write!
                      (int->ptr (cast a : u64) : (MutPtr sys.LinuxPollFd))
                      (sys.LinuxPollFd
                        17
                        4
                        (match fault
                          [(InvalidPollFd) 32]
                          [_ 4]))))
                  1]
                [(= nr 55)
                  (match fault
                    [(InvalidOptionFd) -9]
                    [(StoredError)
                      (unsafe
                        (ptr-write!
                          (int->ptr (cast value : u64) : (MutPtr u32))
                          (cast 9 : u32)))
                      0]
                    [_ (io.panic "lost fd reached getsockopt")])]
                [(= nr 3)
                  (test.assert-i64-eq a 17 "rollback descriptor")
                  (+= rollback-count 1)
                  0]
                [else (io.panic "pending connect syscall")])))
          now)]
      [reply
        (unsafe
          (linux.create backend (& table) req (byte_buf.new)))]
      (test.assert-i64-eq
        reply.calls
        (match fault
          [(InvalidPollFd) 3]
          [_ 4])
        "pending connect budget")
      (test.assert-i64-eq
        rollback-count
        (match fault
          [(StoredError) 1]
          [_ 0])
        "only a stored error still owns the fd")
      (test.assert-true
        (match reply.step
          [(Failed failure) (= failure.code 9)]
          [_ false])
        "pending connect EBADF"))))

(define (main) : i64
  (test.assert-i64-eq
    (comptime (size-of (type sys.UnixAddress)))
    110
    "sockaddr_un size")
  (test.assert-i64-eq
    (comptime (align-of (type sys.UnixAddress)))
    2
    "sockaddr_un alignment")
  (test.assert-i64-eq
    (comptime (offset-of (type sys.UnixAddress) family))
    0
    "sun_family")
  (test.assert-i64-eq
    (comptime (offset-of (type sys.UnixAddress) path))
    2
    "sun_path")
  (atomic-cases 41)
  (atomic-cases 72)
  (atomic-cases 288)
  (test.assert-true
    (match (atomic-operation 288 18 2)
      [(Failed failure)
        (match failure.kind
          [(AdapterCorrupt) true]
          [_ false])]
      [_ false])
    "malformed accepted address closes child")
  (pending-failure (InvalidPollFd))
  (pending-failure (InvalidOptionFd))
  (pending-failure (StoredError))
  (shared-leases)
  (wait-handoff)
  42)