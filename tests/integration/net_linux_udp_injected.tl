;# Script every host entry, including close. A call past the end or out of
;# order fails the fixture. The injected backend never enters the kernel.
(import stdlib.net)
(import stdlib.net_linux as linux)
(import stdlib.net_linux_sys as sys)
(import stdlib.local_ipc_linux as ipc)
(import stdlib.net.ip)
(import stdlib.byte_buf)
(import stdlib.test)
(import stdlib.io)

(defstruct Call
  (number i64)
  (result i64)
  (detail i64))

(define script : (Array Call 64)
  (make-array Call 64))
(define queued : i64
  0)
(define used : i64
  0)
(define tick : i64
  0)
(define cancel-at : i64
  -1)
(define family : i64
  4)
(define peek : i64
  0)
(define capacity : i64
  4)
(define wait-ms : i64
  100)

(define (now [_ctx : i64]) : i64
  tick)

(define (canceled) : bool
  (= used cancel-at))

(define closing-token : i64
  -1)
(define closing-api : net.NetAdapter
  (net.NetAdapter 0 now linux.unsupported))

(define (reset) : unit
  (test.assert-i64-eq used queued "all expected calls reached")
  (set! used 0)
  (set! queued 0)
  (set! tick 0)
  (set! cancel-at -1))

(define (expect [number : i64] [result : i64] [detail : i64]) : unit
  (set! (array-ref script queued) (Call number result detail))
  (+= queued 1))

(define (endpoint) : net.SocketAddr
  (if (= family 4)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 192 0 2 17) 49153))
    (net.V6 (net.SocketAddrV6 (ip.ipv6 8193 3512 0 0 0 0 0 3) 49153 4294967295))))

(unsafe
  (define (mock-host
    [nr : i64]
    [a : i64]
    [b : i64]
    [c : i64]
    [d : i64]
    [e : i64]
    [f : i64]) : i64
    (test.assert-true (< used queued) "unexpected extra syscall")
    (let
      [expected (array-ref script used)]
      (+= used 1)
      (test.assert-i64-eq nr expected.number "syscall order")
      (cond
        [(= nr 41)
          (test.assert-i64-eq
            a
            (if (= family 4)
              2
              10)
            "socket family")
          (test.assert-i64-eq b 526338 "atomic socket flags")]
        [(= nr 72)
          (test.assert-true (and (= b 1030) (= c 0)) "atomic dup flags")]
        [(= nr 54)
          (test.assert-true
            (and
              (= b 41)
              (= c 26)
              (= e 4)
              (=
                (unsafe
                  (ptr-read (int->ptr (cast d : u64) : (Ptr u32))))
                1))
            "IPV6_V6ONLY before bind")]
        [(= nr 49)
          (let
            [addr
              (unsafe
                (ptr-read (int->ptr (cast b : u64) : (Ptr sys.Address))))]
            (test.assert-true
              (and
                (= c (sys.address-size family))
                (= addr.port-high 192)
                (= addr.port-low 1)
                (if (= family 4)
                  (= (array-ref addr.v4-or-flow 3) 17)
                  (and (= addr.scope 4294967295) (= (array-ref addr.v6 15) 3))))
              "encoded port/address/scope"))]
        [(or (= nr 51) (= nr 52))
          (let
            [size
              (unsafe
                (int->ptr (cast c : u64) : (MutPtr u32)))]
            (test.assert-true
              (=
                (unsafe
                  (ptr-read size))
                28)
              "socklen reset")
            (when
              (>= closing-token 0)
              (let
                [req (net.request (net.Close) (net.Datagram) closing-token)]
                [query
                  (net.request (net.LocalAddress) (net.Datagram) closing-token)]
                (test.assert-true
                  (match (call closing-api query).step
                    [(Failed failure)
                      (match failure.kind
                        [(Busy) true]
                        [_ false])]
                    [_ false])
                  "second operation sees active lease")
                (set! closing-token -1)
                (let
                  [reply (call closing-api req)]
                  (test.assert-true
                    (and
                      (= reply.calls 0)
                      (match reply.step
                        [(Complete) true]
                        [_ false]))
                    "close defers to active lease"))
                (test.assert-true
                  (match (call closing-api query).step
                    [(Failed failure)
                      (match failure.kind
                        [(Closed) true]
                        [_ false])]
                    [_ false])
                  "operation after revocation sees Closed")
                (test.assert-true
                  (match (call closing-api req).step
                    [(Failed failure)
                      (match failure.kind
                        [(Closed) true]
                        [_ false])]
                    [_ false])
                  "poison precedes kernel close")))
            (unsafe
              (ptr-write! size (cast expected.detail : u32)))
            (unsafe
              (ptr-write!
                (int->ptr (cast b : u64) : (MutPtr sys.Address))
                (sys.native-address (endpoint)))))]
        [(= nr 44)
          (test.assert-true
            (and
              (= c capacity)
              (= d 0)
              (!= e 0)
              (= f (sys.address-size family)))
            "one sendto")]
        [(= nr 47)
          (let
            [p
              (unsafe
                (int->ptr (cast b : u64) : (MutPtr sys.UserMsg)))]
            [msg
              (unsafe
                (ptr-read p))]
            [iov
              (unsafe
                (ptr-read (int->ptr (cast msg.iov : u64) : (Ptr sys.IoVec))))]
            (test.assert-true
              (and
                (= c peek)
                (= msg.flags 0)
                (= msg.iov-len 1)
                (= msg.name-len 28)
                (= msg.control 0)
                (= msg.control-len 0)
                (= iov.size capacity))
              "clean recvmsg on every attempt")
            (when
              (> capacity 0)
              (unsafe
                (ptr-write! (int->ptr (cast iov.base : u64) : (MutPtr u8)) 211)))
            (unsafe
              (ptr-write!
                (int->ptr (cast msg.name : u64) : (MutPtr sys.Address))
                (sys.native-address (endpoint))))
            (set!
              msg.name-len
              (if (= expected.detail -1)
                7
                (cast (sys.address-size family) : u32)))
            (set!
              msg.flags
              (if (= expected.detail -1)
                32
                (cast expected.detail : u32)))
            (unsafe
              (ptr-write! p msg)))]
        [(= nr 271)
          (let
            [p
              (unsafe
                (int->ptr (cast a : u64) : (MutPtr ipc.LinuxPollFd)))]
            [ts
              (unsafe
                (int->ptr (cast c : u64) : (MutPtr sys.Timespec)))]
            [timeout
              (unsafe
                (ptr-read ts))]
            [pollfd
              (unsafe
                (ptr-read p))]
            (test.assert-true
              (and
                (= b 1)
                (= d 0)
                (= e 8)
                (= f 0)
                (= timeout.sec 0)
                (= timeout.nsec (* wait-ms 1000000))
                (= pollfd.revents 0)
                (= pollfd.events 1))
              "bounded clean poll")
            (set! pollfd.revents (cast expected.detail : i16))
            (unsafe
              (ptr-write! p pollfd))
            (unsafe
              (ptr-write! ts (sys.Timespec 9 9)))
            (+= tick 10))]
        [(= nr 55)
          (let
            [size
              (unsafe
                (int->ptr (cast e : u64) : (MutPtr u32)))]
            (test.assert-true
              (=
                (unsafe
                  (ptr-read size))
                4)
              "option length reset")
            (unsafe
              (ptr-write!
                size
                (if (= expected.detail -1)
                  3
                  4)))
            (unsafe
              (ptr-write!
                (int->ptr (cast d : u64) : (MutPtr u32))
                (cast expected.detail : u32))))]
        [else unit])
      expected.result)))

(define (host) : sys.Host
  (sys.Host
    (sys.Injected
      (lambda ([nr : i64]
        [a : i64]
        [b : i64]
        [c : i64]
        [d : i64]
        [e : i64]
        [f : i64]) : i64
        (unsafe
          (mock-host nr a b c d e f))))
    now))

(define (adapter) : net.NetAdapter
  (unsafe
    (linux.adapter-with-host (host))))

(define (bind [api : net.NetAdapter]) : net.UdpSocket
  (expect 41 17 0)
  (when (= family 6) (expect 54 0 0))
  (expect 49 0 0)
  (match (net.udp-bind api (endpoint) (net.default-limits))
    [(UdpOk socket) socket]
    [_ (io.panic "injected bind")]))

(define (creation) : unit
  (let
    [api (adapter)]
    (set! family 6)
    (expect 41 -22 0)
    (match (net.udp-bind api (endpoint) (net.default-limits))
      [(UdpError failure)
        (test.assert-true (= failure.code 22) "atomic capability unavailable")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "unexpected socket")])
    (expect 41 17 0)
    (expect 54 -13 0)
    (expect 3 -4 0)
    (match (net.udp-bind api (endpoint) (net.default-limits))
      [(UdpError failure)
        (test.assert-true (= failure.code 13) "v6 failure retains errno")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "partial v6 bind")])
    (expect 41 17 0)
    (expect 54 0 0)
    (expect 49 -98 0)
    (expect 3 0 0)
    (match (net.udp-bind api (endpoint) (net.default-limits))
      [(UdpError failure) (test.assert-true (= failure.code 98) "bind cleanup")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "bind failure")])
    (reset)
    (expect 41 17 0)
    (expect 3 0 0)
    (set! cancel-at 1)
    (match (net.udp-bind
      api
      (endpoint)
      (net.NetLimits (net.NoDeadline) canceled 10))
      [(UdpError failure)
        (test.assert-true
          (match failure.kind
            [(Canceled) true]
            [_ false])
          "cancel before setsockopt")]
      [(UdpOk socket)
        (net.cleanup-udp-socket socket)
        (io.panic "canceled construction")])
    (reset)
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (expect 72 -24 0)
      (match (net.udp-duplicate! (&mut socket))
        [(UdpError failure)
          (test.assert-i64-eq failure.code 24 "dup exhausted")]
        [(UdpOk other)
          (net.cleanup-udp-socket other)
          (io.panic "dup error")])
      (expect 51 0 28)
      (test.assert-true
        (match (net.udp-local-address! (&mut socket))
          [(Address a) (= (net.socket-addr-scope-id a) 4294967295)]
          [_ false])
        "dup failure preserves source")
      (expect 3 -4 0)
      (test.assert-true
        (match (net.udp-close! (&mut socket))
          [(Err failure)
            (match failure.kind
              [(Interrupted) true]
              [_ false])]
          [_ false])
        "ambiguous close"))
    (reset)))

(define (datagrams) : unit
  (let
    [api (adapter)]
    [out (byte_buf.from-string "....")]
    (set! family 4)
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (expect 52 -107 0)
      (expect 44 2 0)
      (let
        [r
          (net.udp-send-to!
            (&mut socket)
            (byte_buf.as-bytes (& out))
            0
            4
            (endpoint)
            (net.default-limits))]
        (test.assert-true
          (and
            (= r.count 2)
            (match r.status
              [(Err failure)
                (match failure.kind
                  [(PartialDatagram) true]
                  [_ false])]
              [_ false]))
          "short send is terminal"))
      (expect 52 -107 0)
      (expect 47 -4 0)
      (test.assert-true
        (match (net.udp-try-receive-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4).status
          [(Err failure)
            (match failure.kind
              [(Interrupted) true]
              [_ false])]
          [_ false])
        "try interrupt is terminal")
      (expect 52 -107 0)
      (expect 47 1 -1)
      (let
        [r
          (net.udp-receive-from!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut out))
            0
            4
            (net.default-limits))]
        (test.assert-true
          (and
            (= r.count 1)
            r.truncated?
            (= (array-ref out.slots 0) 211)
            (match r.peer
              [(NoPeer) true]
              [_ false])
            (match r.status
              [(Err failure)
                (match failure.kind
                  [(CommittedMetadata) true]
                  [_ false])]
              [_ false]))
          "committed bad address"))
      (set! peek 2)
      (expect 52 -107 0)
      (expect 47 0 8)
      (test.assert-true
        (match (net.udp-try-peek-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4).status
          [(Err failure)
            (match failure.kind
              [(CommittedMetadata) true]
              [_ false])]
          [_ false])
        "unexpected peek flags")
      (set! peek 0)
      (expect 52 -107 0)
      (expect 47 -11 0)
      (expect 271 1 1)
      (expect 52 -107 0)
      (expect 47 -11 0)
      (expect 271 -4 255)
      (expect 271 1 8)
      (expect 52 -107 0)
      (expect 47 -111 0)
      (test.assert-true
        (match (net.udp-receive-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4
          (net.default-limits)).status
          [(Err failure) (= failure.code 111)]
          [_ false])
        "recheck after readiness and async error")
      (set! tick 0)
      (set! wait-ms 10)
      (expect 52 -107 0)
      (expect 47 -11 0)
      (expect 271 0 0)
      (test.assert-true
        (match (net.udp-receive-from!
          (&mut socket)
          (byte_buf.as-mut-bytes (&mut out))
          0
          4
          (net.NetLimits (net.Deadline 10) canceled 20)).status
          [(Err failure)
            (match failure.kind
              [(TimedOut) true]
              [_ false])]
          [_ false])
        "absolute expiry after poll")
      (expect 52 -107 0)
      (expect 47 0 0)
      (set! cancel-at queued)
      (let
        [r
          (net.udp-receive-from!
            (&mut socket)
            (byte_buf.as-mut-bytes (&mut out))
            0
            4
            (net.NetLimits (net.NoDeadline) canceled 20))]
        (test.assert-true
          (and (net.status-ok? r.status) (= r.count 0))
          "committed empty packet wins"))
      (expect 3 0 0))
    (reset)))

(define (call [api : net.NetAdapter] [req : net.NetRequest]) : net.NetReply
  (api.dispatch api.context req (byte_buf.new)))

(define (create-token [api : net.NetAdapter]) : i64
  (let
    [req (net.request (net.Create) (net.Datagram) -1)]
    (set! req.address (endpoint))
    (set! req.limits (net.default-limits))
    (expect 41 17 0)
    (expect 49 0 0)
    (match (call api req).step
      [(Created token) token]
      [_ (io.panic "registry publication")])))

;: Pause close just after revocation. Let the active claimant leave, then
;: dispatch another claim and close before the winning closer resumes.
(define (revoked-before-handoff) : unit
  (let
    [storage : (Array i64 1280) (make-array i64 1280)]
    [slot
      (unsafe
        (ptr-cast (ptr-addr-of storage) : (MutPtr i64)))]
    [backend (host)]
    [token
      (match (unsafe
        (linux.publish backend slot 17 4 (net.Datagram)))
        [(Created t) t]
        [_ (io.panic "interleaving publication")])]
    [base (* (/ token 256) 8)]
    [live (+ base 2)]
    [query (net.request (net.LocalAddress) (net.Datagram) token)]
    (test.assert-i64-eq
      (unsafe
        (atomic-cas! (ptr-offset slot 3) live (+ live 1)))
      live
      "claim before revoke")
    (test.assert-i64-eq
      (unsafe
        (atomic-cas! slot live (+ base 4)))
      live
      "busy generation revokes in one step")
    (unsafe
      (linux.release-claim backend slot base))
    (test.assert-true
      (match (unsafe
        (linux.dispatch backend slot 0 query (byte_buf.new))).step
        [(Failed failure)
          (match failure.kind
            [(Closed) true]
            [_ false])]
        [_ false])
      "claim between revoke and handoff rejects token")
    (test.assert-i64-eq
      (unsafe
        (atomic-load (ptr-offset slot 3)))
      live
      "rejected claim released")
    (test.assert-true
      (match (unsafe
        (linux.close-token backend slot base (byte_buf.new))).step
        [(Failed failure)
          (match failure.kind
            [(Closed) true]
            [_ false])]
        [_ false])
      "second close cannot take handoff")
    (expect 3 0 0)
    (test.assert-i64-eq
      (unsafe
        (linux.finish-close backend slot base (byte_buf.new))).calls
      1
      "closer releases fd after claimant exits")
    (test.assert-i64-eq
      (unsafe
        (atomic-load slot))
      base
      "cleanup frees the generation")
    (reset)))

(define (reused-descriptor) : unit
  (let
    [api (adapter)]
    [old (create-token api)]
    [close (net.request (net.Close) (net.Datagram) old)]
    (expect 3 -4 0)
    (test.assert-true
      (match (call api close).step
        [(Interrupt) true]
        [_ false])
      "close EINTR")
    (let
      [fresh (create-token api)]
      (test.assert-true (!= old fresh) "fresh generation for same Linux fd")
      (test.assert-i64-eq
        (call api close).calls
        0
        "stale close never enters host")
      (test.assert-i64-eq
        (call api (net.request (net.Duplicate) (net.Datagram) old)).calls
        0
        "stale fcntl")
      (expect 51 0 16)
      (test.assert-true
        (match (call api (net.request (net.LocalAddress) (net.Datagram) fresh)).step
          [(Endpoint _) true]
          [_ false])
        "new owner still live")
      (set! closing-api api)
      (set! closing-token fresh)
      (expect 51 0 16)
      (expect 3 0 0)
      (test.assert-true
        (match (call api (net.request (net.LocalAddress) (net.Datagram) fresh)).step
          [(Endpoint _) true]
          [_ false])
        "last lease performs close")
      (set! close.token (create-token api))
      (expect 3 0 0)
      (test.assert-true
        (match (call api close).step
          [(Complete) true]
          [_ false])
        "new owner close"))
    (reset)))

(define (bad-option [socket : (&mut net.UdpSocket)] [value : i64]) : unit
  (expect 55 0 value)
  (test.assert-true
    (match (net.udp-get-option! socket (net.Broadcast))
      [(OptionError failure)
        (match failure.kind
          [(AdapterCorrupt) true]
          [_ false])]
      [_ false])
    "bad boolean or length"))

(define (bad-poll
  [api : net.NetAdapter]
  [req : net.NetRequest]
  [result : i64]
  [flags : i64]) : unit
  (expect 271 result flags)
  (test.assert-true
    (match (call api req).step
      [(Failed failure)
        (match failure.kind
          [(AdapterCorrupt) true]
          [_ false])]
      [_ false])
    "bad poll result"))

(define (metadata) : unit
  (let
    [api (adapter)]
    (with
      ([socket (bind api) net.cleanup-udp-socket])
      (bad-option (&mut socket) -1)
      (bad-option (&mut socket) 2)
      (expect 55 0 65535)
      (test.assert-true
        (match (net.udp-take-error! (&mut socket))
          [(QueryError failure)
            (match failure.kind
              [(AdapterCorrupt) true]
              [_ false])]
          [_ false])
        "bad SO_ERROR")
      (expect 55 0 111)
      (test.assert-true
        (match (net.udp-take-error! (&mut socket))
          [(SocketError failure) (= failure.code 111)]
          [_ false])
        "consumed refusal")
      (expect 55 0 0)
      (test.assert-true
        (match (net.udp-take-error! (&mut socket))
          [(NoError) true]
          [_ false])
        "cleared pending error")
      (expect 3 0 0))
    (let
      [token (create-token api)]
      [req (net.request (net.WaitRead) (net.Datagram) token)]
      (set! req.value 100)
      (set! req.limits (net.NetLimits (net.Deadline 17) canceled 10))
      (set! wait-ms 17)
      (expect 271 0 0)
      (test.assert-true
        (match (call api req).step
          [(Blocked) true]
          [_ false])
        "direct wait honors smaller absolute deadline")
      (set! wait-ms 7)
      (expect 271 0 0)
      (test.assert-true
        (match (call api req).step
          [(Blocked) true]
          [_ false])
        "rebuild slice from clock after timeout")
      (set! req.limits (net.default-limits))
      (set! wait-ms 73)
      (set! req.value wait-ms)
      (expect 271 1 16)
      (test.assert-true
        (match (call api req).step
          [(Complete) true]
          [_ false])
        "hangup hands back to operation")
      (bad-poll api req 2 1)
      (bad-poll api req 1 4)
      (bad-poll api req 1 0)
      (bad-poll api req -4096 0)
      (bad-poll api req 0 1)
      (expect 271 1 32)
      (test.assert-true
        (match (call api req).step
          [(Failed failure) (= failure.code 9)]
          [_ false])
        "POLLNVAL")
      (test.assert-i64-eq
        (call api (net.request (net.Close) (net.Datagram) token)).calls
        0
        "lost descriptor number never closed"))
    (reset)))

;: Native Linux x86-64 ABI, including every value-result field and pad.
(define (abi-layout) : unit
  (test.assert-true
    (and
      (= (comptime (size-of (type sys.Address))) 28)
      (= (comptime (align-of (type sys.Address))) 4)
      (= (comptime (offset-of (type sys.Address) family)) 0)
      (= (comptime (offset-of (type sys.Address) port-high)) 2)
      (= (comptime (offset-of (type sys.Address) port-low)) 3)
      (= (comptime (offset-of (type sys.Address) v4-or-flow)) 4)
      (= (comptime (offset-of (type sys.Address) v6)) 8)
      (= (comptime (offset-of (type sys.Address) scope)) 24)
      (= (comptime (size-of (type sys.IoVec))) 16)
      (= (comptime (align-of (type sys.IoVec))) 8)
      (= (comptime (offset-of (type sys.IoVec) base)) 0)
      (= (comptime (offset-of (type sys.IoVec) size)) 8)
      (= (comptime (size-of (type sys.UserMsg))) 56)
      (= (comptime (align-of (type sys.UserMsg))) 8)
      (= (comptime (offset-of (type sys.UserMsg) name)) 0)
      (= (comptime (offset-of (type sys.UserMsg) name-len)) 8)
      (= (comptime (offset-of (type sys.UserMsg) pad)) 12)
      (= (comptime (offset-of (type sys.UserMsg) iov)) 16)
      (= (comptime (offset-of (type sys.UserMsg) iov-len)) 24)
      (= (comptime (offset-of (type sys.UserMsg) control)) 32)
      (= (comptime (offset-of (type sys.UserMsg) control-len)) 40)
      (= (comptime (offset-of (type sys.UserMsg) flags)) 48)
      (= (comptime (offset-of (type sys.UserMsg) tail)) 52)
      (= (comptime (size-of (type sys.Timespec))) 16)
      (= (comptime (align-of (type sys.Timespec))) 8)
      (= (comptime (offset-of (type sys.Timespec) sec)) 0)
      (= (comptime (offset-of (type sys.Timespec) nsec)) 8)
      (= (comptime (size-of (type ipc.LinuxPollFd))) 8)
      (= (comptime (align-of (type ipc.LinuxPollFd))) 4)
      (= (comptime (offset-of (type ipc.LinuxPollFd) fd)) 0)
      (= (comptime (offset-of (type ipc.LinuxPollFd) events)) 4)
      (= (comptime (offset-of (type ipc.LinuxPollFd) revents)) 6)
      (= (comptime (size-of (type ipc.LinuxSockLen))) 4)
      (= (comptime (align-of (type ipc.LinuxSockLen))) 4)
      (= (comptime (offset-of (type ipc.LinuxSockLen) value)) 0))
    "Linux user ABI"))

(define (invalid-address? [a : sys.Address] [size : u32] [af : i64]) : bool
  (match (sys.decode a size af)
    [(AddressError _) true]
    [_ false]))

(define (reject-malformed-addresses) : unit
  (set! family 6)
  (let
    [native (sys.native-address (endpoint))]
    (test.assert-true
      (and
        (invalid-address? native 27 6)
        (invalid-address? native 29 6)
        (invalid-address? native 16 4))
      "exact length and family")
    (set! (array-ref native.v4-or-flow 3) 1)
    (test.assert-true (invalid-address? native 28 6) "unexpected IPv6 flowinfo"))
  (set! family 4))

(define (main) : i64
  (abi-layout)
  (reject-malformed-addresses)
  (creation)
  (datagrams)
  (metadata)
  (revoked-before-handoff)
  (reused-descriptor)
  42)