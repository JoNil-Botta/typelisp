;# Scripted Winsock calls in a dedicated PE. Production code still calls the
;# exact C ABI via GetProcAddress. Kernel events stand in for SOCKET owners so
;# the real handle-information check and one-shot cleanup remain observable.
(import stdlib.net_windows_winsock as ws)
(import stdlib.net_windows_socket as core)
(import stdlib.net_windows as udp)
(import stdlib.net_windows_tcp as tcp)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.tests.net_conformance as conformance)
(import stdlib.net.connect)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_windows as native)
(import stdlib.byte_buf as buf)
(import stdlib.ffi)
(import stdlib.test)
(import stdlib.thread)
(import stdlib.time)
(import stdlib.io)

(extern (image-module [name : (Ptr u16)]) : u64 (:symbol "GetModuleHandleW"))
(extern (event
  [attributes : (Ptr u8)]
  [manual : i32]
  [initial : i32]
  [name : (Ptr u16)]) : u64 (:symbol "CreateEventW"))
(extern (close-event [handle : u64]) : i32 (:symbol "CloseHandle"))

(define error-code : i32
  0)
(define error-reads : i64
  0)
(define creates : i64
  0)
(define closes : i64
  0)
(define peer-calls : i64
  0)
(define data-calls : i64
  0)
(define waits : i64
  0)
(define stop-after-wait? : bool
  false)
(define ioctl-failure : i64
  1)
(define bind-failure : i64
  2)
(define readiness-race : i64
  3)
(define truncated-bad-name : i64
  4)
(define network-reset : i64
  5)
(define close-failure : i64
  6)
(define always-blocked : i64
  7)
(define inherited-handle : i64
  8)
(define invalid-handle : i64
  9)
(define partial-send : i64
  11)
(define oversize-send : i64
  12)
(define malformed-peer : i64
  15)
(define invalid-kernel-handle : i64
  18)
(define fault : i64
  0)
(define last-socket : u64
  0)
(define stage : i64
  0)
(define ticks : i64
  100)
(define tick-step : i64
  0)

(define (now-ms [_context : i64]) : i64
  (let
    [now ticks]
    (+= ticks tick-step)
    now))

(define (script-adapter) : net.NetAdapter
  (net.NetAdapter 0 now-ms script-dispatch))

(define (script-dispatch
  [context : i64]
  [req : net.NetRequest]
  [buffer : buf.ByteBuf]) : net.NetReply
  (cfg
    windows
    (let
      [calls : i64 0]
      [step : net.NetStep
        (unsafe
          (udp.dispatch-step (script-adapter) req (&mut buffer) (&mut calls)))]
      (test.assert-i64-eq context 0 "fixture context")
      (net.NetReply step buffer calls))
    (udp.dispatch context req buffer)))

(define setup-expiry : i64
  19)
(define wait-expiry : i64
  20)
(define committed-at-expiry : i64
  21)

(define (address) : net.SocketAddr
  (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 40000 0)))

(define startups : i64
  0)
(define cleanups : i64
  0)
(define startup-failure : i64
  22)
(define startup-in-progress : i64
  27)
(define recycle-socket : i64
  24)
(define duplicate-pending : i64
  25)
(define interrupt-transfer : i64
  26)
(define shared-error : i32
  0)

(define (startup [version : u16] [data : (MutPtr ws.WinsockWsaData)])
  (:export-symbol "udp_test_startup") : i32
  (test.assert-true (= version 514) "Winsock 2.2")
  (when (= fault startup-failure) (return 10055))
  (when (= fault startup-in-progress) (return 10036))
  (unsafe
    (set! (deref data).version version))
  (+= startups 1)
  0)

(defenum SelectProvider
  (ScriptedSelect)
  (NativeSelect ws.WinsockTable))

(define select-provider : SelectProvider
  (ScriptedSelect))

(define (cleanup)
  (:export-symbol "udp_test_cleanup") : i32
  (+= cleanups 1)
  (match select-provider
    [(NativeSelect original)
      (return
        (unsafe
          (original.cleanup)))]
    [_ unit])
  (set! error-code 10093)
  0)

(define (last-error)
  (:export-symbol "udp_test_error") : i32
  (+= error-reads 1)
  error-code)

(defstruct SecurityAttributes
  (length u32)
  (descriptor (Ptr u8))
  (inherit i32))

(defenum TcpScript
  (DatagramOnly)
  (Immediate)
  (Deferred)
  (Refused)
  (BadSize)
  (MissingValue)
  (BadSet)
  (LostWake)
  (StopAfterWake)
  (TimedAfterWake)
  (BadPeer)
  (InheritedPeer)
  (BlockAccept)
  (AcceptRace)
  (Partial)
  (Zero)
  (Reset)
  (ReadRace)
  (ProgressAtExpiry))

(define script : TcpScript
  (DatagramOnly))
(define connects : i64
  0)
(define accepts : i64
  0)
(define shutdowns : i64
  0)

(define (tcp?) : bool
  (match script
    [(DatagramOnly) false]
    [_ true]))

(define udp-family : i64
  0)
(define udp-peer : net.NetPeer
  (net.NoPeer))
(define udp-queued : i32
  -1)
(define udp-width : i32
  0)
(define udp-flags : i32
  0)
(define udp-result : i32
  0)
(define udp-error : i32
  0)
(define udp-name-size : i32
  0)
(define udp-name-damage : i64
  0)
(define udp-canceled? : bool
  false)

(define (ipv4-script?) : bool
  (or (= udp-family 4) (= fault recycle-socket)))

(define (script-peer [port : i64]) : net.SocketAddr
  (if (= udp-family 4)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
    (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) port 0))))

(define (same-endpoint? [a : net.SocketAddr] [b : net.SocketAddr]) : bool
  (and
    (= (net.socket-addr-port a) (net.socket-addr-port b))
    (= (net.socket-addr-scope-id a) (net.socket-addr-scope-id b))
    (ip.ip-eq? (& (net.socket-addr-ip a)) (& (net.socket-addr-ip b)))))

(define (expect-name-scratch
  [name : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)]) : unit
  (test.assert-true
    (=
      (unsafe
        (ptr-read size))
      28)
    "fresh full sockaddr length")
  (let
    [bytes
      (unsafe
        (ptr-cast name : (Ptr u8)))]
    (for [i (iterator.range 0 28)]
      (test.assert-true
        (=
          (unsafe
            (ptr-read (ptr-offset bytes i)))
          0)
        "zeroed sockaddr scratch"))))

(define (decode-script-destination [p : (Ptr ws.WinsockSockAddr)] [size : i32]) : net.SocketAddr
  (test.assert-true
    (= size (core.name-size udp-family))
    "outgoing sockaddr length")
  (let
    [name (core.blank-name)]
    [src
      (unsafe
        (ptr-cast p : (Ptr u8)))]
    [dst
      (unsafe
        (ptr-cast (ptr-addr-of name) : (MutPtr u8)))]
    (for [i (iterator.range 0 (cast size : i64))]
      (unsafe
        (ptr-write! (ptr-offset dst i) (ptr-read (ptr-offset src i)))))
    (match (core.decode name size udp-family)
      [(Address endpoint) endpoint]
      [_ (io.panic "invalid outgoing sockaddr")])))

(define (script-send [s : u64] [data : (Ptr u8)] [n : i32] [flags : i32]) : i32
  (test.assert-true
    (and (= s last-socket) (not (ptr-null? data)) (= n udp-width) (= flags 0))
    "scripted UDP send ABI")
  (+= data-calls 1)
  (set! error-code udp-error)
  udp-result)

(define (script-receive [s : u64] [data : (MutPtr u8)] [n : i32] [flags : i32]) : i32
  (test.assert-true
    (and
      (= s last-socket)
      (not (ptr-null? data))
      (= n udp-width)
      (= flags udp-flags))
    "scripted UDP receive ABI")
  (+= data-calls 1)
  (when
    (!= udp-error 0)
    (set! error-code udp-error)
    (when
      (and (> udp-result n) (> n 0))
      (unsafe
        (ptr-write! data 213)))
    (return udp-result))
  (when (= udp-queued -1) (set! error-code 10035) (return -1))
  (let
    [count
      (if (< n udp-queued)
        n
        udp-queued)]
    [truncated? (< n udp-queued)]
    (when (= flags 0) (set! udp-queued -1))
    (when
      (> count 0)
      (unsafe
        (ptr-write! (ptr-offset data (- (cast count : i64) 1)) 213)))
    (set! udp-canceled? true)
    (if truncated?
      (begin
        (set! error-code 10040)
        -1)
      count)))

(define (socket
  [af : i32]
  [kind : i32]
  [protocol : i32]
  [info : (MutPtr ws.WinsockProtocolInfoW)]
  [group : u32]
  [flags : u32])
  (:export-symbol "udp_test_socket") : u64
  (test.assert-true (and (= group 0) (= flags 129)) "secure WSASocketW flags")
  (test.assert-true
    (and
      (ptr-null? info)
      (=
        af
        (if (ipv4-script?)
          2
          23))
      (=
        kind
        (if (tcp?)
          1
          2))
      (=
        protocol
        (if (tcp?)
          6
          17)))
    "socket type and protocol")
  (when
    (= fault invalid-handle)
    (set! error-code 10055)
    (return (bit-not (cast 0 : u64))))
  (+= creates 1)
  (when
    (= fault invalid-kernel-handle)
    (set! last-socket 1234605616436508552)
    (return last-socket))
  (when (= fault setup-expiry) (set! ticks 120))
  (set! stage 1)
  (when (= fault recycle-socket) (return last-socket))
  (let
    [attrs : SecurityAttributes (SecurityAttributes 24 (ptr-null : (Ptr u8)) 1)]
    (set!
      last-socket
      (event
        (if (= fault inherited-handle)
          (unsafe
            (ptr-cast (ptr-addr-of attrs) : (Ptr u8)))
          (ptr-null : (Ptr u8)))
        0
        0
        (ptr-null : (Ptr u16)))))
  (test.assert-true (!= last-socket 0) "event owner")
  last-socket)

(define (duplicate-info
  [_s : u64]
  [_pid : u32]
  [_info : (MutPtr ws.WinsockProtocolInfoW)])
  (:export-symbol "udp_test_duplicate") : i32
  (io.panic "in-process owners must share the verified socket"))

(define (ioctl [s : u64] [command : i32] [value : (MutPtr u32)])
  (:export-symbol "udp_test_ioctl") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (= command (cast 2147772030 : i32))
      (=
        (unsafe
          (ptr-read value))
        1)
      (= stage 1))
    "FIONBIO setup")
  (unsafe
    (ptr-write! value 0))
  (set! stage 2)
  (if (= fault ioctl-failure)
    (begin
      (set! error-code 10045)
      -1)
    0))

(define udp-option-size : i32
  4)
(define udp-option-value : i32
  0)
(define udp-pending : i32
  0)

(define (expect-udp-option [s : u64] [level : i32] [key : i32] [size : i32]) : unit
  (test.assert-true
    (and
      (= s last-socket)
      (= size 4)
      (or
        (and
          (= key 4)
          (=
            level
            (if (= udp-family 4)
              0
              41)))
        (and
          (= level 65535)
          (or (= key 4103) (and (= key 32) (= udp-family 4))))))
    "four-byte UDP option at family-appropriate level"))

(define (set-option
  [s : u64]
  [level : i32]
  [name : i32]
  [data : (Ptr u8)]
  [length : i32])
  (:export-symbol "udp_test_set") : i32
  (when
    (and (!= udp-family 0) (= stage 4))
    (expect-udp-option s level name length)
    (set!
      udp-option-value
      (unsafe
        (ptr-read (ptr-cast data : (Ptr i32)))))
    (return 0))
  (test.assert-true
    (and
      (= stage 2)
      (= s last-socket)
      (= level 41)
      (= name 27)
      (= length 4)
      (=
        (unsafe
          (ptr-read (ptr-cast data : (Ptr i32))))
        1))
    "four-byte IPV6_V6ONLY before bind")
  (set! stage 3)
  0)

(define (bind-event [s : u64] [name : (Ptr ws.WinsockSockAddr)] [size : i32])
  (:export-symbol "udp_test_bind") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (=
        stage
        (if (ipv4-script?)
          2
          3))
      (=
        size
        (if (ipv4-script?)
          16
          28))
      (=
        (unsafe
          (deref name).family)
        (if (ipv4-script?)
          2
          23)))
    "bind family and order")
  (set! stage 4)
  (if (= fault bind-failure)
    (begin
      (set! error-code 10048)
      -1)
    0))

(define (close-socket [s : u64])
  (:export-symbol "udp_test_close") : i32
  (+= closes 1)
  (match select-provider
    [(NativeSelect original)
      (return
        (unsafe
          (original.close s)))]
    [_ unit])
  (test.assert-true (> startups cleanups) "close while leased")
  (when
    conformance.transfer-active?
    (test.assert-i64-eq
      (conformance.take-transfer (net.Close) 0).result
      0
      "matrix close"))
  (when
    (= fault invalid-kernel-handle)
    (test.assert-true
      (= s 1234605616436508552)
      "full-width SOCKET reached rollback")
    (set! error-code 10004)
    (return -1))
  (when
    (= fault recycle-socket)
    (test.assert-true (= s last-socket) "recycled event handle")
    (return 0))
  (test.assert-true
    (and (or (tcp?) (= s last-socket)) (!= (close-event s) 0))
    "exactly one close")
  ;; A setup error must already have been captured.
  (set! error-code 10004)
  (if (= fault close-failure)
    -1
    0))

(define (peer
  [s : u64]
  [name : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)])
  (:export-symbol "udp_test_peer") : i32
  (test.assert-true
    (and
      (= s last-socket)
      (=
        (unsafe
          (ptr-read size))
        28)
      (=
        (unsafe
          (deref name).family)
        0))
    "fresh peer preflight")
  (+= peer-calls 1)
  (when
    (!= udp-family 0)
    (expect-name-scratch name size)
    (match udp-peer
      [(Peer endpoint)
        (unsafe
          (ptr-write!
            (ptr-cast name : (MutPtr core.Name))
            (core.encode endpoint))
          (ptr-write! size (core.name-size udp-family)))
        (return 0)]
      [_ unit]))
  (when
    conformance.transfer-active?
    (set!
      error-code
      (if (= (conformance.take-transfer (net.Preflight) 0).result -2)
        10004
        10057))
    (return -1))
  (when
    (= fault malformed-peer)
    (unsafe
      (ptr-write! size -1))
    (return 0))
  (set! error-code 10057)
  -1)

(define (send-to
  [s : u64]
  [data : (Ptr u8)]
  [n : i32]
  [flags : i32]
  [to : (Ptr ws.WinsockSockAddr)]
  [size : i32])
  (:export-symbol "udp_test_send") : i32
  (when
    (!= udp-family 0)
    (test.assert-true
      (same-endpoint? (decode-script-destination to size) (script-peer 40000))
      "sendto endpoint")
    (return (script-send s data n flags)))
  (test.assert-true
    (and
      (= s last-socket)
      (not (ptr-null? data))
      (= flags 0)
      (= size 28)
      (=
        (unsafe
          (deref to).family)
        23))
    "sendto ABI and addressable empty view")
  (+= data-calls 1)
  (when
    conformance.transfer-active?
    (return
      (cast
        (unsafe
          (conformance.take-write (net.SendTo) (cast n : i64) data))
        : i32)))
  (cond
    [(= fault partial-send) 0]
    [(= fault oversize-send)
      (set! error-code 10040)
      -1]
    [else n]))

(define option-calls : i64
  0)

(define (get-option
  [s : u64]
  [level : i32]
  [name : i32]
  [data : (MutPtr u8)]
  [size : (MutPtr i32)])
  (:export-symbol "udp_test_get") : i32
  (when
    (!= udp-family 0)
    (expect-udp-option
      s
      level
      name
      (unsafe
        (ptr-read size)))
    (+= option-calls 1)
    (unsafe
      (ptr-write! size udp-option-size)
      (ptr-write!
        (ptr-cast data : (MutPtr i32))
        (if (= name 4103)
          udp-pending
          udp-option-value)))
    (when (= name 4103) (set! udp-pending 0))
    (return 0))
  (test.assert-true
    (and
      (= s last-socket)
      (= level 65535)
      (= name 4103)
      (=
        (unsafe
          (ptr-read size))
        4))
    "SO_ERROR query ABI")
  (+= option-calls 1)
  (when
    (tcp?)
    (when
      (match script
        [(MissingValue) true]
        [_ false])
      (return 0))
    (unsafe
      (ptr-write!
        (ptr-cast data : (MutPtr i32))
        (match script
          [(Refused) 10061]
          [_ 0]))
      (ptr-write!
        size
        (match script
          [(BadSize) 3]
          [_ 4])))
    (return 0))
  (when
    (= fault duplicate-pending)
    (unsafe
      (ptr-write! (ptr-cast data : (MutPtr i32)) shared-error))
    (set! shared-error 0)
    (return 0))
  (unsafe
    (ptr-write! (ptr-cast data : (MutPtr i32)) 10054)
    (ptr-write! size 3))
  0)

(define (receive-from
  [s : u64]
  [data : (MutPtr u8)]
  [n : i32]
  [flags : i32]
  [from : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)])
  (:export-symbol "udp_test_receive") : i32
  (when
    (!= udp-family 0)
    (expect-name-scratch from size)
    (let
      [name (core.encode (script-peer 40000))]
      (cond
        [(= udp-name-damage 1) (set! name.family 0)]
        [(= udp-name-damage 2) (set! (array-ref name.body 0) 1)]
        [else unit])
      (unsafe
        (ptr-write! (ptr-cast from : (MutPtr core.Name)) name)
        (ptr-write! size udp-name-size)))
    (return (script-receive s data n flags)))
  (test.assert-true
    (and
      (= s last-socket)
      (not (ptr-null? data))
      (=
        (unsafe
          (ptr-read size))
        28)
      (=
        (unsafe
          (deref from).family)
        0))
    "fresh fromlen and addressable buffer")
  (+= data-calls 1)
  (unsafe
    (ptr-write! (ptr-cast from : (MutPtr core.Name)) (core.encode (address))))
  (when
    conformance.transfer-active?
    (test.assert-i64-eq (cast flags : i64) 0 "matrix UDP recvfrom flags")
    (return
      (cast
        (conformance.take-transfer (net.ReceiveFrom) (cast n : i64)).result
        : i32)))
  (cond
    [(or
      (= fault always-blocked)
      (= fault wait-expiry)
      (and (= fault readiness-race) (< data-calls 3)))
      (unsafe
        (ptr-write! size -1))
      (set! error-code 10035)
      -1]
    [(= fault truncated-bad-name)
      (test.assert-true (and (= n 0) (= flags 2)) "MSG_PEEK at zero capacity")
      (unsafe
        (ptr-write! size 16))
      (set! error-code 10040)
      -1]
    [(= fault interrupt-transfer)
      (set! error-code 10004)
      -1]
    [(= fault network-reset)
      (set! error-code 10054)
      -1]
    [else
      (test.assert-true (and (= n 1) (= flags 0)) "receive shape")
      (when (= fault committed-at-expiry) (set! ticks 120))
      (unsafe
        (ptr-write! data 213))
      1]))

(extern (signal-event [handle : u64]) : i32 (:symbol "SetEvent"))
(extern (wait-event [handle : u64] [timeout : u32]) : u32 (:symbol "WaitForSingleObject"))

(define entered : u64
  0)
(define resume : u64
  0)
(define native-revoke? : bool
  false)

(define (select-read
  [nfds : i32]
  [read-set : (MutPtr ws.WinsockFdSet)]
  [write-set : (MutPtr ws.WinsockFdSet)]
  [except-set : (MutPtr ws.WinsockFdSet)]
  [timeout : (Ptr ws.WinsockTimeval)])
  (:export-symbol "udp_test_select") : i32
  (match select-provider
    [(NativeSelect original)
      (+= waits 1)
      (test.assert-true
        (and
          (= nfds 0)
          (not (ptr-null? read-set))
          (ptr-null? write-set)
          (ptr-null? except-set)
          (=
            (unsafe
              (deref read-set).count)
            1)
          (=
            (unsafe
              (deref timeout).seconds)
            0)
          (=
            (unsafe
              (deref timeout).microseconds)
            100000))
        "one native read slice capped at 100 ms")
      (test.assert-true
        (!= (signal-event entered) 0)
        "entered select with live lease")
      (when
        native-revoke?
        (test.assert-true
          (= (wait-event resume 10000) 0)
          "resume native select after revocation"))
      (let
        [rc
          (unsafe
            (original.select nfds read-set write-set except-set timeout))]
        (test.assert-i64-eq
          (cast rc : i64)
          0
          "native select timed out on live socket")
        (unless
          native-revoke?
          (test.assert-true
            (= (wait-event resume 10000) 0)
            "cancel before returning from readiness"))
        (return rc))]
    [_ unit])
  (test.assert-true
    (not conformance.transfer-active?)
    "matrix does not enter select")
  (when
    (match script
      [(or (AcceptRace) (ReadRace)) true]
      [_ false])
    (test.assert-true
      (and
        (not (ptr-null? read-set))
        (ptr-null? write-set)
        (ptr-null? except-set)
        (=
          (unsafe
            (deref read-set).count)
          1)
        (=
          (unsafe
            (deref timeout).microseconds)
          20000))
      "stream read wait")
    (+= waits 1)
    (return 1))
  (when
    (tcp?)
    (test.assert-true
      (and
        (= nfds 0)
        (ptr-null? read-set)
        (not (ptr-null? write-set))
        (not (ptr-null? except-set))
        (=
          (unsafe
            (deref write-set).count)
          1)
        (=
          (unsafe
            (deref except-set).count)
          1)
        (=
          (array-ref
            (unsafe
              (deref write-set).sockets)
            0)
          last-socket)
        (=
          (array-ref
            (unsafe
              (deref except-set).sockets)
            0)
          last-socket)
        (=
          (unsafe
            (deref timeout).seconds)
          0)
        (=
          (unsafe
            (deref timeout).microseconds)
          20000))
      "fresh write/exception interests")
    (+= waits 1)
    (match script
      [(Refused)
        (unsafe
          (set! (deref write-set).count 0))
        (return 1)]
      [(BadSet) (return 1)]
      [(LostWake)
        (when (= waits 1) (set! error-code 10004) (return -1))
        (when
          (= waits 2)
          (unsafe
            (set! (deref write-set).count 0)
            (set! (deref except-set).count 0))
          (return 0))]
      [(or (StopAfterWake) (TimedAfterWake)) (set! ticks 120)]
      [_ unit])
    (unsafe
      (set! (deref except-set).count 0))
    (return 1))
  (test.assert-true
    (and
      (= nfds 0)
      (ptr-null? write-set)
      (ptr-null? except-set)
      (not (ptr-null? read-set))
      (=
        (unsafe
          (deref read-set).count)
        1)
      (=
        (array-ref
          (unsafe
            (deref read-set).sockets)
          0)
        last-socket)
      (=
        (unsafe
          (deref timeout).seconds)
        0)
      (=
        (unsafe
          (deref timeout).microseconds)
        (cond
          [(= tick-step 13) 7000]
          [(= fault wait-expiry) 20000]
          [else 100000])))
    "bounded fresh select")
  (+= waits 1)
  (when (= fault wait-expiry) (set! ticks 120))
  (if (= waits 1)
    (begin
      (unsafe
        (set! (deref read-set).count 0))
      0)
    1))

(define (cancel-probe) : bool
  (and stop-after-wait? (> waits 0)))

;: Use one live kernel event for two disjoint synthetic SOCKET lifetimes.
;: A stale token must never reach the provider after the number is recycled.
(define (reused-handle) : unit
  (set! fault recycle-socket)
  (set! last-socket (event (ptr-null : (Ptr u8)) 0 0 (ptr-null : (Ptr u16))))
  (test.assert-true (!= last-socket 0) "event for handle reuse")
  (let
    [host : net.NetAdapter (script-adapter)]
    [req : net.NetRequest (net.request (net.Create) (net.Datagram) -1)]
    [old-token : i64 -1]
    [before : i64 closes]
    (set! req.address (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0)))
    (set! req.limits (net.default-limits))
    (for [i (iterator.range 0 2)]
      (match (host.dispatch 0 req (buf.new)).step
        [(Created token)
          (when
            (= i 1)
            (test.assert-true
              (!= old-token token)
              "new generation for reused SOCKET")
            (match (host.dispatch
              0
              (net.request (net.Close) (net.Datagram) old-token)
              (buf.new)).step
              [(Failed e)
                (match e.kind
                  [(Closed) unit]
                  [_ (io.panic "stale error kind")])]
              [_ (io.panic "closed new owner by stale token")])
            (test.assert-i64-eq
              closes
              (+ before 1)
              "no native close for stale token"))
          (set! old-token token)
          (match (host.dispatch
            0
            (net.request (net.Close) (net.Datagram) token)
            (buf.new)).step
            [(Complete) unit]
            [_ (io.panic "close live generation")])]
        [_ (io.panic "recycled socket bind")]))
    (test.assert-i64-eq closes (+ before 2) "one close per numeric lifetime"))
  (test.assert-true (!= (close-event last-socket) 0) "release fixture event"))

(define (owner-step [op : net.NetOperation] [token : i64]) : net.NetStep
  (let
    [req : net.NetRequest (net.request op (net.Datagram) token)]
    (set! req.address (address))
    (set! req.limits (net.default-limits))
    (script-dispatch 0 req (buf.new)).step))

(define (new-token [op : net.NetOperation] [token : i64]) : i64
  (match (owner-step op token)
    [(Created value) value]
    [_ (io.panic "expected fresh owner")]))

(define (close-token [token : i64]) : unit
  (match (owner-step (net.Close) token)
    [(Complete) unit]
    [_ (io.panic "close live owner")]))

(define (native-bind-address) : net.SocketAddr
  (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 0 0)))

(define (native-canceled?) : bool
  (= (wait-event resume 0) 0))

(define (cancel-worker [_arg : i64]) : i64
  (match (net.udp-bind (udp.adapter) (native-bind-address) (net.default-limits))
    [(UdpError _) (io.panic "bind native cancel socket")]
    [(UdpOk socket)
      (with
        ([owner socket net.cleanup-udp-socket])
        (let
          [out (buf.new)]
          [reply
            (net.udp-receive-from!
              (&mut owner)
              (buf.as-mut-bytes (&mut out))
              0
              0
              (net.NetLimits (net.NoDeadline) native-canceled? 16))]
          (match reply.status
            [(Err e)
              (match e.kind
                [(Canceled) 42]
                [_ (io.panic "native wait cancellation kind")])]
            [_ (io.panic "native wait was not canceled")])))]))

(define (native-owner-dispatch [operation : net.NetOperation] [token : i64]) : net.NetReply
  (let
    [adapter (udp.adapter)]
    [req (net.request operation (net.Datagram) token)]
    (set! req.address (native-bind-address))
    (set! req.value 100)
    (set! req.limits (net.default-limits))
    (adapter.dispatch adapter.context req (buf.new))))

(define (wait-worker [token : i64]) : i64
  (let
    [reply (native-owner-dispatch (net.WaitRead) token)]
    (test.assert-i64-eq reply.calls 1 "one native select on revoked token")
    (match reply.step
      [(Blocked) 42]
      [_ (io.panic "native wait did not return timeout")])))

(define (assert-native-revoked [token : i64]) : unit
  (let
    [reply (native-owner-dispatch (net.LocalAddress) token)]
    (test.assert-i64-eq reply.calls 0 "revoked token does not dispatch")
    (match reply.step
      [(Failed e)
        (match e.kind
          [(Closed) unit]
          [_ (io.panic "revoked token error")])]
      [_ (io.panic "revoked token still live")])))

;: The events keep the readiness claim live across the controller's action.
;: Cancellation races the native select. Revocation precedes native select so
;: its timeout proves closesocket was deferred. The cancellation worker owns
;: its public UdpSocket; only the private dispatch test shares a token.
(define (native-wait-case [close? : bool]) : unit
  (set! native-revoke? close?)
  (set! entered (event (ptr-null : (Ptr u8)) 1 0 (ptr-null : (Ptr u16))))
  (set! resume (event (ptr-null : (Ptr u8)) 1 0 (ptr-null : (Ptr u16))))
  (let
    [token
      (if close?
        (match (native-owner-dispatch (net.Create) -1).step
          [(Created value) value]
          [_ (io.panic "create native wait token")])
        -1)]
    [worker-entry
      (if close?
        wait-worker
        cancel-worker)]
    [before-waits waits]
    [before-closes closes]
    [before-cleanups cleanups]
    (match (unsafe
      (thread.spawn worker-entry token))
      [(ThreadSpawnErr _) (io.panic "spawn native waiter")]
      [(ThreadSpawnOk worker)
        (test.assert-i64-eq
          (cast (wait-event entered 10000) : i64)
          0
          "wait entered")
        (when
          close?
          (let
            [reply (native-owner-dispatch (net.Close) token)]
            (match reply.step
              [(Complete) unit]
              [_ (io.panic "revoke waiting token")])
            (test.assert-i64-eq reply.calls 0 "active wait owns cleanup")
            (assert-native-revoked token)))
        (test.assert-i64-eq closes before-closes "native close deferred")
        (test.assert-i64-eq cleanups before-cleanups "Winsock cleanup deferred")
        (test.assert-true (!= (signal-event resume) 0) "release native waiter")
        (match (unsafe
          (thread.wait-for (& worker) 10000))
          [(ThreadWaitReady) unit]
          [_ (io.panic "native waiter exceeded bound")])
        (match (unsafe
          (thread.join worker))
          [(ThreadJoinOk result)
            (test.assert-i64-eq result 42 "native waiter completed")]
          [_ (io.panic "join native waiter")])])
    (when close? (assert-native-revoked token))
    (test.assert-i64-eq waits (+ before-waits 1) "one native readiness slice")
    (test.assert-i64-eq closes (+ before-closes 1) "one native socket close")
    (test.assert-i64-eq
      cleanups
      (+ before-cleanups 1)
      "one native Winsock cleanup"))
  (test.assert-true (!= (close-event entered) 0) "close entered event")
  (test.assert-true (!= (close-event resume) 0) "close resume event"))

(define probes : i64
  0)

;: The second setup probe runs after startup and before the generation recheck.
(define (pause-duplicate) : bool
  (+= probes 1)
  (when
    (= probes 2)
    (test.assert-true (!= (signal-event entered) 0) "worker acquired lease")
    (test.assert-true (= (wait-event resume 10000) 0) "resume duplicate"))
  false)

(define (copy-worker [token : i64]) : i64
  (let
    [req : net.NetRequest (net.request (net.Duplicate) (net.Datagram) token)]
    (set! req.limits (net.NetLimits (net.NoDeadline) pause-duplicate 16))
    (match (script-dispatch 0 req (buf.new)).step
      [(Created copy) copy]
      [(Failed e)
        (match e.kind
          [(Closed) -1]
          [_ (io.panic "duplicate race error")])]
      [_ (io.panic "duplicate race result")])))

;: A paused duplicate either survives a sibling close or rejects the recycled
;: source generation. In both schedules another thread can duplicate meanwhile.
(define (duplicate-race [close-source? : bool]) : unit
  (set! fault 0)
  (set! probes 0)
  (set! entered (event (ptr-null : (Ptr u8)) 0 0 (ptr-null : (Ptr u16))))
  (set! resume (event (ptr-null : (Ptr u8)) 0 0 (ptr-null : (Ptr u16))))
  (let
    [before : i64 closes]
    [source : i64 (new-token (net.Create) -1)]
    [sibling : i64 (new-token (net.Duplicate) source)]
    (match (unsafe
      (thread.spawn copy-worker source))
      [(ThreadSpawnErr _) (io.panic "spawn duplicate")]
      [(ThreadSpawnOk worker)
        (test.assert-true (= (wait-event entered 10000) 0) "wait for duplicate")
        (let
          [survivor : i64
            (if close-source?
              sibling
              source)]
          (close-token
            (if close-source?
              source
              sibling))
          (let
            [replacement : i64 (new-token (net.Duplicate) survivor)]
            (test.assert-true (!= (signal-event resume) 0) "release duplicate")
            (match (unsafe
              (thread.join worker))
              [(ThreadJoinErr _) (io.panic "join duplicate")]
              [(ThreadJoinOk result)
                (if close-source?
                  (test.assert-i64-eq result -1 "stale source rejected")
                  (close-token result))])
            (close-token replacement)
            (test.assert-i64-eq closes before "survivor retains socket")
            (close-token survivor)))])
    (test.assert-i64-eq closes (+ before 1) "one native close after race")
    (test.assert-i64-eq startups cleanups "duplicate race lease balance"))
  (test.assert-true (!= (close-event entered) 0) "close ready event")
  (test.assert-true (!= (close-event resume) 0) "close resume event"))

(define (owner-capacity) : unit
  (set! fault 0)
  (let
    [before : i64 closes]
    [source : i64 (new-token (net.Create) -1)]
    [copy : i64 (new-token (net.Duplicate) source)]
    [sibling : i64 (new-token (net.Duplicate) copy)]
    [owners : (Array i64 256) (make-array i64 256)]
    (close-token source)
    (test.assert-i64-eq
      closes
      before
      "source-first close retains shared socket")
    (set! (array-ref owners 0) copy)
    (set! (array-ref owners 1) sibling)
    (for [i (iterator.range 2 256)]
      (set! (array-ref owners i) (new-token (net.Duplicate) sibling)))
    (test.assert-i64-eq
      (% (array-ref owners 2) 256)
      (% source 256)
      "source slot reused")
    (match (owner-step (net.Duplicate) source)
      [(Failed e)
        (match e.kind
          [(Closed) unit]
          [_ (io.panic "stale generation")])]
      [_ (io.panic "duplicated reused source")])
    (match (owner-step (net.Duplicate) sibling)
      [(Failed e)
        (match e.kind
          [(ResourceExhausted) unit]
          [_ (io.panic "capacity error")])]
      [_ (io.panic "exceeded owner capacity")])
    (test.assert-i64-eq
      (- startups cleanups)
      256
      "exhaustion balances fresh lease")
    (for [i (iterator.range 0 255)]
      (close-token (array-ref owners i)))
    (test.assert-i64-eq closes before "all but last owner closed")
    (test.assert-i64-eq (- startups cleanups) 1 "last lease live")
    (close-token (array-ref owners 255))
    (test.assert-i64-eq closes (+ before 1) "final reference closes once")
    (test.assert-i64-eq startups cleanups "all owner leases discharged")))

(define (cancel-second-probe) : bool
  (+= probes 1)
  (= probes 2))

;: Advance time between dispatch validation and select on a live socket.
(define (dispatch-boundaries) : unit
  (set! fault 0)
  (let
    [token (new-token (net.Create) -1)]
    [req (net.request (net.WaitRead) (net.Datagram) token)]
    [before waits]
    (set! req.value 100)
    (set! req.limits (net.NetLimits (net.Deadline 120) net.never-canceled 1))
    (set! ticks 100)
    (set! tick-step 13)
    (let
      [reply (script-dispatch 0 req (buf.new))]
      (test.assert-i64-eq reply.calls 1 "clamped wait"))
    (set! req.operation (net.WaitWrite))
    (set! ticks 100)
    (set! tick-step 20)
    (let
      [reply (script-dispatch 0 req (buf.new))]
      (test.assert-i64-eq reply.calls 0 "expired before select")
      (match reply.step
        [(Failed e)
          (match e.kind
            [(TimedOut) unit]
            [_ (io.panic "expired wait kind")])]
        [_ (io.panic "expired wait")]))
    (set! ticks 100)
    (set! probes 0)
    (set! req.limits (net.NetLimits (net.Deadline 120) cancel-second-probe 1))
    (match (script-dispatch 0 req (buf.new)).step
      [(Failed e)
        (match e.kind
          [(Canceled) unit]
          [_ (io.panic "cancel priority")])]
      [_ (io.panic "canceled select")])
    (test.assert-i64-eq waits (+ before 1) "only clamped select reached host")
    (set! ticks 100)
    (set! tick-step 0)
    (set! req.operation (net.Preflight))
    (set! req.limits (net.default-limits))
    (let
      [peers peer-calls]
      (for [i (iterator.range 0 2)]
        (set!
          req.value
          (if (= i 0)
            -1
            2))
        (let
          [reply (script-dispatch 0 req (buf.new))]
          (test.assert-i64-eq reply.calls 0 "invalid preflight costs no calls")
          (match reply.step
            [(Failed e)
              (match e.kind
                [(InvalidRange) unit]
                [_ (io.panic "preflight kind")])]
            [_ (io.panic "invalid preflight accepted")])))
      (test.assert-i64-eq
        peer-calls
        peers
        "invalid preflight skipped getpeername"))
    (close-token token)))

;: Hold a claim across close. Revocation must finish before this claim returns.
(cfg
  windows
  (define (deferred-close) : unit
    (let
      [token (new-token (net.Create) -1)]
      [before closes]
      [leases cleanups]
      (match (unsafe
        (core.lock-token token))
        [(LookupError _) (io.panic "claim live owner")]
        [(Locked slot)
          (close-token token)
          (match (owner-step (net.PeerAddress) token)
            [(Failed e)
              (match e.kind
                [(Closed) unit]
                [_ (io.panic "claim revoked generation")])]
            [_ (io.panic "revoked owner live")])
          (test.assert-i64-eq closes before "active socket retained")
          (test.assert-i64-eq cleanups leases "active startup retained")
          (unsafe
            (core.unlock slot))])
      (test.assert-i64-eq closes (+ before 1) "last user closes socket")
      (test.assert-i64-eq cleanups (+ leases 1) "last user releases startup"))))

; Exercise the public factory against the installed Winsock table. A
; cancellation observed inside socket setup must release the unpublished
; socket before dropping its startup lease.
(define (resolver-cancellation) : unit
  (set! fault 0)
  (let
    [before creates]
    [closed closes]
    [started startups]
    [released cleanups]
    [servers (array (config.Nameserver (ip.V6 (ip.ipv6 0 0 0 0 0 0 0 1)) 53 0))]
    [suffixes (make-array String 0)]
    [opened
      (native.open
        (config.from-explicit
          (& servers)
          (& suffixes)
          (buf.str-as-bytes "192.0.2.7 local.test\n")
          1000))]
    (match opened
      [(OpenFailed _) (io.panic "prepare explicit resolver")]
      [(Opened state)
        (let
          [deadline (+ (udp.now-ms 0) 3000)]
          [request (resolver.Request (OnlyV4) deadline 1)]
          (for [phase (iterator.range 0 2)]
            (match (native.resolve!
              (&mut state)
              "network.test."
              request
              (lambda () : bool
                (or (= phase 0) (> creates before))))
              [(ResolveFailed (Canceled)) unit]
              [_ (io.panic "expected cancellation during resolver setup")])
            (test.assert-i64-eq (- creates before) phase "resolver creates")
            (test.assert-i64-eq (- closes closed) phase "resolver closes")
            (test.assert-i64-eq (- startups started) phase "resolver startups")
            (test.assert-i64-eq (- cleanups released) phase "resolver cleanups"))
          (match (native.resolve!
            (&mut state)
            "local.test."
            request
            net.never-canceled)
            [(Resolved addresses)
              (test.assert-i64-eq addresses.len 1 "resolver reuse")]
            [_ (io.panic "resolver unusable after cancellation")])
          (test.assert-i64-eq (- creates before) 1 "hosts hit opens no sockets"))])))

; Exercise the public connect factory with counted Winsock ownership. Expire
; its real deadline after creation, then reuse the resolver for a winner.
(define (resolver-connect-ownership) : unit
  (set! fault 0)
  (set! script (Immediate))
  (let
    [before creates]
    [closed closes]
    [started startups]
    [released cleanups]
    [servers (make-array config.Nameserver 0)]
    [suffixes (make-array String 0)]
    [state
      (match (native.open
        (config.from-explicit
          (& servers)
          (& suffixes)
          (buf.str-as-bytes "::1 local.test\n")
          1000))
        [(Opened owner) owner]
        [_ (io.panic "prepare hosts-only resolver")])]
    [expiry (+ (udp.now-ms 0) 250)]
    (match (native.resolve-and-connect!
      (&mut state)
      "local.test"
      443
      (connect.Request (OnlyV6) expiry 128 1)
      (lambda () : bool
        (when
          (and (> creates before) (< (udp.now-ms 0) expiry))
          (match (time.sleep-ms 251)
            [(OkTimeUnit) unit]
            [_ (io.panic "sleep failed")]))
        false))
      [(Stopped (TimedOut) attempts)
        (test.assert-i64-eq attempts.count 1 "expired during TCP construction")]
      [_ (io.panic "expected destination timeout")])
    (test.assert-i64-eq creates (+ before 1) "one provisional socket")
    (test.assert-i64-eq closes (+ closed 1) "provisional socket closed once")
    (test.assert-i64-eq startups (+ started 1) "one provisional startup")
    (test.assert-i64-eq cleanups (+ released 1) "provisional startup released")
    (match (native.resolve-and-connect!
      (&mut state)
      "local.test"
      443
      (connect.Request (OnlyV6) (+ (udp.now-ms 0) 3000) 128 1)
      net.never-canceled)
      [(Connected stream _)
        (test.assert-i64-eq closes (+ closed 1) "winner still open")
        (net.cleanup-tcp-stream stream)]
      [_ (io.panic "expected destination after timeout")])
    (test.assert-i64-eq creates (+ before 2) "one winning socket")
    (test.assert-i64-eq closes (+ closed 2) "winning socket closed once")
    (test.assert-i64-eq startups (+ started 2) "one winning startup")
    (test.assert-i64-eq cleanups (+ released 2) "winning startup released"))
  (set! script (DatagramOnly)))

(define (run-cases) : unit
  (cfg
    windows
    (match (core.create-error (ws.WinsockLoadUnavailable 126))
      [(Failed e)
        (test.assert-i64-eq e.code 126 "loader-provided GetLastError")
        (match e.domain
          [(WindowsKernel) unit]
          [_ (io.panic "loader code domain")])]
      [_ (io.panic "loader failure")])
    unit)
  (dispatch-boundaries)
  (cfg windows (deferred-close) unit)
  (set! waits 0)
  (reused-handle)
  (duplicate-race true)
  (duplicate-race false)
  (owner-capacity)
  (set! fault setup-expiry)
  (match (net.udp-bind
    (script-adapter)
    (address)
    (net.NetLimits (net.Deadline 120) net.never-canceled 30))
    [(UdpError e)
      (match e.kind
        [(TimedOut) unit]
        [_ (io.panic "compound setup deadline")])]
    [(UdpOk bad)
      (net.cleanup-udp-socket bad)
      (io.panic "expired setup")])
  (test.assert-i64-eq stage 1 "expiry before FIONBIO")
  (test.assert-i64-eq closes creates "deadline setup cleanup")
  (set! ticks 100)
  (set! fault invalid-kernel-handle)
  (match (net.udp-bind (script-adapter) (address) (net.default-limits))
    [(UdpError e)
      (test.assert-i64-eq e.code 6 "GetLastError preserved across closesocket")
      (match e.domain
        [(WindowsKernel) unit]
        [_ (io.panic "kernel error domain")])]
    [(UdpOk bad)
      (net.cleanup-udp-socket bad)
      (io.panic "invalid kernel handle")])
  (test.assert-i64-eq closes creates "kernel failure cleanup")
  (set! fault inherited-handle)
  (while (<= fault invalid-handle)
    (match (net.udp-bind (script-adapter) (address) (net.default-limits))
      [(UdpError e)
        (if (= fault inherited-handle)
          (match e.kind
            [(Unavailable) unit]
            [_ (io.panic "inherited event")])
          (test.assert-i64-eq e.code 10055 "INVALID_SOCKET"))]
      [(UdpOk bad)
        (net.cleanup-udp-socket bad)
        (io.panic "bad handle publication")])
    (test.assert-i64-eq closes creates "handle rejection cleanup")
    (+= fault 1))
  (set! fault ioctl-failure)
  (while (<= fault bind-failure)
    (match (net.udp-bind (script-adapter) (address) (net.default-limits))
      [(UdpError e)
        (test.assert-i64-eq
          e.code
          (if (= fault ioctl-failure)
            10045
            10048)
          "immediate error before close")]
      [(UdpOk bad)
        (net.cleanup-udp-socket bad)
        (io.panic "construction should fail")])
    (test.assert-i64-eq closes creates "unpublished owner cleanup")
    (+= fault 1))
  (match (net.udp-bind (script-adapter) (address) (net.default-limits))
    [(UdpError _) (io.panic "injected bind")]
    [(UdpOk owner)
      (with
        ([s owner net.cleanup-udp-socket])
        (let
          [out : buf.ByteBuf (buf.push (buf.new) (cast 0 : u8))]
          [result : net.NetIoResult
            (net.udp-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1
              (net.default-limits))]
          (test.assert-true
            (net.status-ok? result.status)
            "readiness race eventually commits")
          (test.assert-i64-eq
            (cast (buf.ref (& out) 0) : i64)
            213
            "committed byte")
          (test.assert-i64-eq peer-calls 3 "one preflight per attempt")
          (test.assert-i64-eq data-calls 3 "one transfer per attempt")
          (test.assert-i64-eq waits 3 "timeout then readiness then would-block")
          (let
            [before : i64 data-calls]
            (test.assert-true
              (net.status-ok?
                (net.udp-try-send-to!
                  (&mut s)
                  (buf.as-bytes (& out))
                  0
                  0
                  (address)).status)
              "empty send")
            (set! fault partial-send)
            (match (net.udp-send-to!
              (&mut s)
              (buf.as-bytes (& out))
              0
              1
              (address)
              (net.default-limits)).status
              [(Err e)
                (match e.kind
                  [(PartialDatagram) unit]
                  [_ (io.panic "short send kind")])]
              [_ (io.panic "short send")])
            (set! fault oversize-send)
            (match (net.udp-send-to!
              (&mut s)
              (buf.as-bytes (& out))
              0
              1
              (address)
              (net.default-limits)).status
              [(Err e) (test.assert-i64-eq e.code 10040 "oversize send")]
              [_ (io.panic "message too large")])
            (set! fault malformed-peer)
            (match (net.udp-try-send-to!
              (&mut s)
              (buf.as-bytes (& out))
              0
              1
              (address)).status
              [(Err e)
                (match e.kind
                  [(AdapterCorrupt) unit]
                  [_ (io.panic "malformed peer")])]
              [_ (io.panic "preflight accepted")])
            (test.assert-i64-eq
              (- data-calls before)
              3
              "no retry or data after bad preflight"))
          (match (net.udp-take-error! (&mut s))
            [(QueryError e)
              (match e.kind
                [(AdapterCorrupt) unit]
                [_ (io.panic "invalid optlen")])]
            [_ (io.panic "malformed SO_ERROR")])
          (test.assert-i64-eq option-calls 1 "consuming query is never retried")
          (let
            [source : u64 last-socket]
            [closed-before : i64 closes]
            (set! fault startup-failure)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError e)
                (test.assert-i64-eq e.code 10055 "fresh startup failure")]
              [(UdpOk bad)
                (net.cleanup-udp-socket bad)
                (io.panic "duplicate without lease")])
            (test.assert-i64-eq
              (- startups cleanups)
              1
              "failed startup needs no cleanup")
            (test.assert-i64-eq
              closes
              closed-before
              "startup failure leaves socket live")
            (set! fault duplicate-pending)
            (set! shared-error 10054)
            (match (net.udp-duplicate! (&mut s))
              [(UdpError _) (io.panic "duplicate shared pending error")]
              [(UdpOk dup)
                (with
                  ([d dup net.cleanup-udp-socket])
                  (test.assert-true
                    (= source last-socket)
                    "original verified SOCKET")
                  (test.assert-i64-eq
                    (- startups cleanups)
                    2
                    "independent lease")
                  (match (net.udp-take-error! (&mut d))
                    [(SocketError e)
                      (test.assert-i64-eq
                        e.code
                        10054
                        "duplicate consumes reset")]
                    [_ (io.panic "duplicate pending error")])
                  (match (net.udp-take-error! (&mut s))
                    [(NoError) unit]
                    [_ (io.panic "source retained consumed error")]))])
            (test.assert-i64-eq
              closes
              closed-before
              "duplicate-first close retains source"))
          (set! fault interrupt-transfer)
          (let
            [before : i64 data-calls]
            [wait-before : i64 waits]
            (match (net.udp-try-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1).status
              [(Err e)
                (match e.kind
                  [(Interrupted)
                    (test.assert-i64-eq e.code 10004 "WSAEINTR retained")]
                  [_ (io.panic "interrupt kind")])]
              [_ (io.panic "interrupted try succeeded")])
            (test.assert-i64-eq
              data-calls
              (+ before 1)
              "try does not retry interrupt")
            (set! fault always-blocked)
            (match (net.udp-try-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1).status
              [(Err e)
                (match e.kind
                  [(WouldBlock)
                    (test.assert-i64-eq e.code 10035 "WSAEWOULDBLOCK retained")]
                  [_ (io.panic "would-block kind")])]
              [_ (io.panic "would-block try succeeded")])
            (test.assert-i64-eq data-calls (+ before 2) "one transfer per try")
            (test.assert-i64-eq waits wait-before "try never polls"))
          (set! fault truncated-bad-name)
          (let
            [peek : net.NetIoResult
              (net.udp-try-peek-from!
                (&mut s)
                (buf.as-mut-bytes (&mut out))
                0
                0)]
            (match peek.status
              [(Err e)
                (match e.kind
                  [(CommittedMetadata) unit]
                  [_ (io.panic "metadata kind")])]
              [_ (io.panic "short name")])
            (test.assert-true
              (and (= peek.count 0) peek.truncated?)
              "committed zero truncation")
            (match peek.peer
              [(NoPeer) unit]
              [_ (io.panic "partial peer")]))
          (set! fault network-reset)
          (match (net.udp-try-receive-from!
            (&mut s)
            (buf.as-mut-bytes (&mut out))
            0
            1).status
            [(Err e) (test.assert-i64-eq e.code 10054 "deferred reset")]
            [_ (io.panic "reset")])
          (set! fault always-blocked)
          (set! waits 0)
          (set! stop-after-wait? true)
          (match (net.udp-receive-from!
            (&mut s)
            (buf.as-mut-bytes (&mut out))
            0
            1
            (net.NetLimits (net.NoDeadline) cancel-probe 20)).status
            [(Err e)
              (match e.kind
                [(Canceled) unit]
                [_ (io.panic "cancel kind")])]
            [_ (io.panic "cancel after select")])
          (test.assert-i64-eq waits 1 "cancel after first sliced wait")
          (let
            [finite : net.NetLimits
              (net.NetLimits (net.Deadline 120) net.never-canceled 20)]
            (set! stop-after-wait? false)
            (set! waits 0)
            (set! fault wait-expiry)
            (match (net.udp-receive-from!
              (&mut s)
              (buf.as-mut-bytes (&mut out))
              0
              1
              finite).status
              [(Err e)
                (match e.kind
                  [(TimedOut) unit]
                  [_ (io.panic "wait deadline kind")])]
              [_ (io.panic "deadline lost")])
            (test.assert-i64-eq waits 1 "one finite slice until expiry")
            (set! ticks 100)
            (set! fault committed-at-expiry)
            (test.assert-true
              (net.status-ok?
                (net.udp-receive-from!
                  (&mut s)
                  (buf.as-mut-bytes (&mut out))
                  0
                  1
                  finite).status)
              "committed datagram beats expiry")
            (test.assert-i64-eq ticks 120 "expiry during native receive"))
          (set! fault close-failure)
          (match (net.udp-close! (&mut s))
            [(Err e) (test.assert-i64-eq e.code 10004 "close failure")]
            [_ (io.panic "ambiguous close")])))])
  (test.assert-i64-eq
    startups
    cleanups
    "every successful startup cleaned exactly once")
  (test.assert-true (> error-reads 0) "WSAGetLastError called")
  (test.assert-i64-eq closes creates "lexical close did not retry"))

(define (connect-once [s : u64] [name : (Ptr ws.WinsockSockAddr)] [size : i32])
  (:export-symbol "tcp_test_connect") : i32
  (when
    (!= udp-family 0)
    (test.assert-true
      (and (= s last-socket) (= stage 4))
      "UDP connect after bind")
    (let
      [endpoint (decode-script-destination name size)]
      (match udp-peer
        [(Peer current)
          (unless (same-endpoint? current endpoint) (set! udp-queued -1))]
        [_ unit])
      (set! udp-peer (net.Peer endpoint)))
    (+= connects 1)
    (return 0))
  (test.assert-true
    (and
      (= stage 3)
      (= s last-socket)
      (= size 28)
      (=
        (unsafe
          (deref name).family)
        23))
    "connect after v6-only")
  (+= connects 1)
  (match script
    [(Immediate) 0]
    [_
      (set! error-code 10035)
      -1]))

(define (listen-once [s : u64] [backlog : i32])
  (:export-symbol "tcp_test_listen") : i32
  (test.assert-true
    (and (= s last-socket) (= stage 4) (= backlog 128))
    "bound listener backlog")
  0)

(define (accept-event
  [_s : u64]
  [name : (MutPtr ws.WinsockSockAddr)]
  [size : (MutPtr i32)])
  (:export-symbol "tcp_test_accept") : u64
  (+= accepts 1)
  (test.assert-i64-eq
    (cast
      (unsafe
        (ptr-read size))
      : i64)
    28
    "fresh accept capacity")
  (match script
    [(AcceptRace)
      (when
        (< accepts 3)
        (set! error-code 10035)
        (return ws.winsock-invalid-socket))]
    [(BlockAccept)
      (set! error-code 10035)
      (return ws.winsock-invalid-socket)]
    [_ unit])
  (let
    [attrs (SecurityAttributes 24 (ptr-null : (Ptr u8)) 1)]
    (set!
      last-socket
      (event
        (match script
          [(InheritedPeer)
            (unsafe
              (ptr-cast (ptr-addr-of attrs) : (Ptr u8)))]
          [_ (ptr-null : (Ptr u8))])
        0
        0
        (ptr-null : (Ptr u16)))))
  (+= creates 1)
  (set! stage 1)
  (unsafe
    (ptr-write! (ptr-cast name : (MutPtr core.Name)) (core.encode (address)))
    (ptr-write!
      size
      (match script
        [(BadPeer) 27]
        [_ 28])))
  last-socket)

(define read-attempts : i64
  0)

(define (stream-read [s : u64] [p : (MutPtr u8)] [size : i32] [flags : i32])
  (:export-symbol "tcp_test_read") : i32
  (when (!= udp-family 0) (return (script-receive s p size flags)))
  (+= data-calls 1)
  (test.assert-true (and (> size 0) (or (= flags 0) (= flags 2))) "recv ABI")
  (+= read-attempts 1)
  (when
    conformance.transfer-active?
    (test.assert-true (and (= s last-socket) (= flags 0)) "matrix TCP recv ABI")
    (let
      [result
        (unsafe
          (conformance.take-read (cast size : i64) p))]
      (when (= result -2) (set! error-code 10004) (return -1))
      (return (cast result : i32))))
  (match script
    [(ReadRace)
      (cond
        [(= read-attempts 1)
          (set! error-code 10004)
          -1]
        [(<= read-attempts 3)
          (set! error-code 10035)
          -1]
        [else
          (unsafe
            (ptr-write! p 51))
          1])]
    [(ProgressAtExpiry)
      (set! ticks 120)
      (unsafe
        (ptr-write! p 51))
      1]
    [(Reset)
      (set! error-code 10054)
      -1]
    [(Zero) 0]
    [_
      (unsafe
        (ptr-write!
          p
          (if (= flags 2)
            85
            51)))
      1]))

(define (stream-write [s : u64] [p : (Ptr u8)] [size : i32] [flags : i32])
  (:export-symbol "tcp_test_write") : i32
  (when (!= udp-family 0) (return (script-send s p size flags)))
  (+= data-calls 1)
  (test.assert-true (and (> size 0) (= flags 0) (not (ptr-null? p))) "send ABI")
  (when
    conformance.transfer-active?
    (test.assert-true (= s last-socket) "matrix TCP send socket")
    (return
      (cast
        (unsafe
          (conformance.take-write (net.Write) (cast size : i64) p))
        : i32)))
  (match script
    [(Zero) 0]
    [_ 1]))

(define (shutdown-event [_s : u64] [direction : i32])
  (:export-symbol "tcp_test_shutdown") : i32
  (test.assert-i64-eq
    (cast direction : i64)
    (if (= shutdowns 0)
      1
      0)
    "shutdown only the remaining half")
  (+= shutdowns 1)
  0)

(define (expect-no-peer [peer : net.NetPeer]) : unit
  (match peer
    [(NoPeer) unit]
    [_ (io.panic "unexpected UDP peer metadata")]))

(define (expect-udp-error
  [result : net.NetIoResult]
  [kind : net.NetErrorKind]
  [code : i64]) : unit
  (match result.status
    [(Err e)
      (test.assert-true (= e.kind kind) "UDP error kind")
      (test.assert-i64-eq e.code code "UDP raw error code")
      (when
        (> code 0)
        (test.assert-true (= e.domain (net.WindowsWsa)) "UDP raw error domain"))]
    [_ (io.panic "expected UDP error")])
  (expect-no-peer result.peer))

(define (try-udp
  [s : (&mut net.UdpSocket)]
  [data : (&mut buf.ByteBuf)]
  [op : net.NetOperation]
  [start : i64]
  [count : i64]) : net.NetIoResult
  (match op
    [(Send) (net.udp-try-send! s (buf.as-bytes (& (deref data))) start count)]
    [(SendTo)
      (net.udp-try-send-to!
        s
        (buf.as-bytes (& (deref data)))
        start
        count
        (script-peer 40000))]
    [(Receive) (net.udp-try-receive! s (buf.as-mut-bytes data) start count)]
    [(PeekDatagram) (net.udp-try-peek! s (buf.as-mut-bytes data) start count)]
    [(ReceiveFrom)
      (net.udp-try-receive-from! s (buf.as-mut-bytes data) start count)]
    [(PeekFrom) (net.udp-try-peek-from! s (buf.as-mut-bytes data) start count)]
    [_ (io.panic "unexpected UDP operation")]))

(define (one-udp-attempt
  [s : (&mut net.UdpSocket)]
  [data : (&mut buf.ByteBuf)]
  [op : net.NetOperation]
  [count : i64]
  [transfers : i64]) : net.NetIoResult
  (let
    [before-peers peer-calls]
    [before-data data-calls]
    [before-waits waits]
    [result (try-udp s data op 0 count)]
    (test.assert-i64-eq peer-calls (+ before-peers 1) "fresh preflight per try")
    (test.assert-i64-eq
      data-calls
      (+ before-data transfers)
      "one data call per eligible try")
    (test.assert-i64-eq waits before-waits "try never polls")
    result))

(define (udp-packet-result
  [result : net.NetIoResult]
  [count : i64]
  [truncated? : bool]
  [peer : net.NetPeer]) : unit
  (test.assert-true (net.status-ok? result.status) "UDP packet succeeds")
  (test.assert-true
    (and
      (= result.count count)
      (= result.truncated? truncated?)
      (not result.eof?))
    "UDP packet count and truncation")
  (match peer
    [(Peer expected)
      (match result.peer
        [(Peer actual)
          (test.assert-true
            (same-endpoint? actual expected)
            "complete packet source")]
        [_ (io.panic "missing UDP packet peer")])]
    [(NoPeer) (expect-no-peer result.peer)]))

(define (udp-opposites
  [s : (&mut net.UdpSocket)]
  [data : (&mut buf.ByteBuf)]
  [connected? : bool]) : unit
  (let
    [ops
      (if connected?
        (array (net.SendTo) (net.ReceiveFrom) (net.PeekFrom))
        (array (net.Send) (net.Receive) (net.PeekDatagram)))]
    (for [i (iterator.range 0 3)]
      (expect-udp-error
        (one-udp-attempt s data (array-ref ops i) 1 0)
        (if connected?
          (net.AlreadyConnected)
          (net.NotConnected))
        (if connected?
          0
          10057)))))

(define (udp-io-matrix
  [s : (&mut net.UdpSocket)]
  [data : (&mut buf.ByteBuf)]
  [connected? : bool]) : unit
  (let
    [send-op
      (if connected?
        (net.Send)
        (net.SendTo))]
    [peek-op
      (if connected?
        (net.PeekDatagram)
        (net.PeekFrom))]
    [read-op
      (if connected?
        (net.Receive)
        (net.ReceiveFrom))]
    [peer
      (if connected?
        (net.NoPeer)
        (net.Peer (script-peer 40000)))]
    [sizes
      (array
        (ann 0 : i64)
        (ann 1 : i64)
        (- net.datagram-max 1)
        net.datagram-max)]
    (udp-opposites s data connected?)
    (for [i (iterator.range 0 4)]
      (let
        [n (array-ref sizes i)]
        (set! udp-width (cast n : i32))
        (set! udp-result udp-width)
        (udp-packet-result
          (one-udp-attempt s data send-op n 1)
          n
          false
          (net.NoPeer))
        (set! udp-queued udp-width)
        (set! udp-flags 2)
        (udp-packet-result (one-udp-attempt s data peek-op n 1) n false peer)
        (udp-packet-result (one-udp-attempt s data peek-op n 1) n false peer)
        (set! udp-flags 0)
        (udp-packet-result (one-udp-attempt s data read-op n 1) n false peer)
        (when
          (> n 0)
          (test.assert-i64-eq
            (cast (buf.ref (& (deref data)) (- n 1)) : i64)
            213
            "copied prefix"))
        (expect-udp-error
          (one-udp-attempt s data read-op n 1)
          (net.WouldBlock)
          10035)
        (when
          (< n net.datagram-max)
          (set! udp-queued (+ udp-width 1))
          (set! udp-flags 2)
          (udp-packet-result (one-udp-attempt s data peek-op n 1) n true peer)
          (set! udp-flags 0)
          (udp-packet-result (one-udp-attempt s data read-op n 1) n true peer)
          (expect-udp-error
            (one-udp-attempt s data read-op n 1)
            (net.WouldBlock)
            10035))))
    (let
      [before-peers peer-calls]
      [before-data data-calls]
      [ops (array send-op peek-op read-op)]
      (for [i (iterator.range 0 3)]
        (let
          [op (array-ref ops i)]
          (expect-udp-error
            (try-udp s data op 0 (+ net.datagram-max 1))
            (net.InvalidRange)
            0)
          (expect-udp-error (try-udp s data op -1 1) (net.InvalidRange) 0)
          (expect-udp-error
            (try-udp s data op 1 9223372036854775807)
            (net.InvalidRange)
            0)))
      (test.assert-i64-eq
        peer-calls
        before-peers
        "invalid ranges skip peer lookup")
      (test.assert-i64-eq
        data-calls
        before-data
        "invalid ranges skip data call"))
    (set! udp-width 2)
    (for [n (iterator.range 0 2)]
      (let
        [before-data data-calls]
        [before-peers peer-calls]
        [before-waits waits]
        (set! udp-result (cast n : i32))
        (let
          [result
            (if connected?
              (net.udp-send!
                s
                (buf.as-bytes (& (deref data)))
                0
                2
                (net.default-limits))
              (net.udp-send-to!
                s
                (buf.as-bytes (& (deref data)))
                0
                2
                (script-peer 40000)
                (net.default-limits)))]
          (expect-udp-error result (net.PartialDatagram) 0)
          (test.assert-i64-eq result.count n "short count preserved"))
        (test.assert-i64-eq
          data-calls
          (+ before-data 1)
          "partial send is never retried")
        (test.assert-i64-eq
          peer-calls
          (+ before-peers 1)
          "partial send has one preflight")
        (test.assert-i64-eq waits before-waits "partial send never waits")))
    (set! udp-result 3)
    (expect-udp-error
      (one-udp-attempt s data send-op 2 1)
      (net.AdapterCorrupt)
      0)
    (set! udp-width 1)
    (set! udp-result 2)
    (set! udp-error 10040)
    (set! (array-ref (deref data).slots 0) 17)
    (let
      [before-data data-calls]
      [before-peers peer-calls]
      [before-waits waits]
      [result
        (if connected?
          (net.udp-receive! s (buf.as-mut-bytes data) 0 1 (net.default-limits))
          (net.udp-receive-from!
            s
            (buf.as-mut-bytes data)
            0
            1
            (net.default-limits)))]
      (expect-udp-error result (net.CommittedMetadata) 0)
      (test.assert-true
        (and (= result.count 0) (not result.truncated?) (not result.eof?))
        "impossible receive count trusts no bytes")
      (test.assert-i64-eq
        (cast (buf.ref (& (deref data)) 0) : i64)
        17
        "impossible receive count leaves output untouched")
      (test.assert-i64-eq data-calls (+ before-data 1) "no receive retry")
      (test.assert-i64-eq peer-calls (+ before-peers 1) "one receive preflight")
      (test.assert-i64-eq waits before-waits "no receive wait"))
    (set! udp-error 10054)
    (set! udp-result -1)
    (let
      [result (one-udp-attempt s data read-op 1 1)]
      (expect-udp-error result (net.ConnectionReset) 10054)
      (test.assert-true
        (and (= result.count 0) (not result.truncated?))
        "reset commits no bytes"))
    (set! udp-error 0)))

(defstruct UdpErrorCase
  (code i32)
  (kind net.NetErrorKind))

(define (udp-host-errors [s : (&mut net.UdpSocket)] [data : (&mut buf.ByteBuf)]) : unit
  (let
    [cases
      (array
        (UdpErrorCase 10004 (net.Interrupted))
        (UdpErrorCase 10013 (net.PermissionDenied))
        (UdpErrorCase 10024 (net.ResourceExhausted))
        (UdpErrorCase 10035 (net.WouldBlock))
        (UdpErrorCase 10040 (net.MessageTooLarge))
        (UdpErrorCase 10047 (net.UnsupportedAddressFamily))
        (UdpErrorCase 10048 (net.AddressInUse))
        (UdpErrorCase 10049 (net.AddressNotAvailable))
        (UdpErrorCase 10051 (net.NetworkUnreachable))
        (UdpErrorCase 10054 (net.ConnectionReset))
        (UdpErrorCase 10056 (net.AlreadyConnected))
        (UdpErrorCase 10057 (net.NotConnected))
        (UdpErrorCase 10060 (net.TimedOut))
        (UdpErrorCase 10061 (net.ConnectionRefused))
        (UdpErrorCase 10065 (net.NetworkUnreachable))
        (UdpErrorCase 10091 (net.Unavailable)))]
    [before error-reads]
    (set! udp-width 1)
    (set! udp-result -1)
    (for [i (iterator.range 0 (length cases))]
      (let
        [case (array-ref cases i)]
        (set! udp-error case.code)
        (expect-udp-error
          (one-udp-attempt s data (net.SendTo) 1 1)
          case.kind
          (cast case.code : i64))))
    (test.assert-i64-eq
      (- error-reads before)
      (* 2 (length cases))
      "one error read per preflight and send"))
  (set! udp-error 0))

(define (udp-invalid-destination
  [s : (&mut net.UdpSocket)]
  [data : (& buf.ByteBuf)]) : unit
  (let
    [before-peers peer-calls]
    [before-data data-calls]
    [wrong-family
      (if (= udp-family 6)
        (net.empty-address)
        (address))]
    [bad-scope
      (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) 40000 4294967296))]
    (expect-udp-error
      (net.udp-try-send-to! s (buf.as-bytes data) 0 1 wrong-family)
      (net.UnsupportedAddressFamily)
      0)
    (expect-udp-error
      (net.udp-try-send-to! s (buf.as-bytes data) 0 1 bad-scope)
      (net.InvalidEndpoint)
      0)
    (test.assert-i64-eq
      peer-calls
      before-peers
      "invalid endpoint skips preflight")
    (test.assert-i64-eq data-calls before-data "invalid endpoint skips sendto")))

(define (udp-invalid-source
  [s : (&mut net.UdpSocket)]
  [data : (&mut buf.ByteBuf)]
  [size : i32]
  [damage : i64]
  [truncated? : bool]) : unit
  (set! udp-name-size size)
  (set! udp-name-damage damage)
  (set! udp-width 1)
  (set!
    udp-queued
    (if truncated?
      2
      1))
  (set! udp-flags 2)
  (set! (array-ref (deref data).slots 0) 0)
  (let
    [peek (one-udp-attempt s data (net.PeekFrom) 1 1)]
    (expect-udp-error peek (net.CommittedMetadata) 0)
    (test.assert-true
      (and (= peek.count 1) (= peek.truncated? truncated?))
      "committed peek prefix")
    (test.assert-i64-eq
      (cast (buf.ref (& (deref data)) 0) : i64)
      213
      "payload prefix survives metadata failure"))
  (set! udp-flags 0)
  (set! (array-ref (deref data).slots 0) 0)
  (let
    [receive (one-udp-attempt s data (net.ReceiveFrom) 1 1)]
    (expect-udp-error receive (net.CommittedMetadata) 0)
    (test.assert-true
      (and (= receive.count 1) (= receive.truncated? truncated?))
      "committed receive prefix"))
  (test.assert-i64-eq
    (cast (buf.ref (& (deref data)) 0) : i64)
    213
    "committed receive copies payload")
  (expect-udp-error
    (one-udp-attempt s data (net.ReceiveFrom) 1 1)
    (net.WouldBlock)
    10035)
  (set! udp-name-damage 0)
  (set! udp-name-size (core.name-size udp-family)))

(define (expect-invalid-option [result : net.NetOptionResult]) : unit
  (match result
    [(OptionError e)
      (test.assert-true (= e.kind (net.AdapterCorrupt)) "invalid option result")]
    [_ (io.panic "malformed option accepted")]))

(define (expect-option [result : net.NetOptionResult] [expected : i64]) : unit
  (match result
    [(Option value) (test.assert-i64-eq value expected "UDP option result")]
    [_ (io.panic "UDP option failed")]))

(define (udp-options [s : (&mut net.UdpSocket)] [copy : (&mut net.UdpSocket)]) : unit
  (expect-option (net.udp-set-option! s (net.UnicastHopLimit) 255) 255)
  (test.assert-i64-eq (cast udp-option-value : i64) 255 "hop setter DWORD")
  (expect-option (net.udp-get-option! copy (net.UnicastHopLimit)) 255)
  (set! udp-option-value 0)
  (expect-invalid-option (net.udp-get-option! s (net.UnicastHopLimit)))
  (set! udp-option-value 256)
  (expect-invalid-option (net.udp-get-option! s (net.UnicastHopLimit)))
  (set! udp-option-value 42)
  (set! udp-option-size 3)
  (expect-invalid-option (net.udp-get-option! s (net.UnicastHopLimit)))
  (set! udp-option-size 4)
  (when
    (= udp-family 4)
    (expect-option (net.udp-set-option! s (net.Broadcast) 1) 1)
    (test.assert-i64-eq (cast udp-option-value : i64) 1 "broadcast setter BOOL")
    (set! udp-option-value -7)
    (expect-option (net.udp-get-option! copy (net.Broadcast)) 1)
    (set! udp-option-size 1)
    (expect-invalid-option (net.udp-get-option! s (net.Broadcast))))
  (set! udp-option-size 5)
  (set! udp-pending 10054)
  (let
    [before option-calls]
    (match (net.udp-take-error! copy)
      [(QueryError e)
        (test.assert-true (= e.kind (net.AdapterCorrupt)) "malformed SO_ERROR")]
      [_ (io.panic "malformed SO_ERROR accepted")])
    (test.assert-i64-eq
      option-calls
      (+ before 1)
      "malformed query consumed once"))
  (set! udp-option-size 4)
  (match (net.udp-take-error! s)
    [(NoError) unit]
    [_ (io.panic "malformed query failed to clear shared error")]))

(define (transfer-canceled?) : bool
  udp-canceled?)

(define (expect-udp-peer [s : (&mut net.UdpSocket)] [expected : net.SocketAddr]) : unit
  (match (net.udp-peer-address! s)
    [(Address actual)
      (test.assert-true (same-endpoint? actual expected) "shared UDP peer")]
    [_ (io.panic "missing UDP peer")]))

(define (udp-transfer-matrix [family : i64]) : unit
  (set! udp-family family)
  (set! udp-peer (net.NoPeer))
  (set! udp-name-size (core.name-size family))
  (set! fault 0)
  (match (net.udp-bind (script-adapter) (script-peer 0) (net.default-limits))
    [(UdpError _) (io.panic "script UDP bind")]
    [(UdpOk socket)
      (with
        ([s socket net.cleanup-udp-socket])
        (let
          [n (+ net.datagram-max 1)]
          [data (buf.ByteBuf (__tl_make-array u8 n) n)]
          (udp-io-matrix (&mut s) (&mut data) false)
          (udp-host-errors (&mut s) (&mut data))
          (udp-invalid-destination (&mut s) (& data))
          (udp-invalid-source (&mut s) (&mut data) 15 0 false)
          (udp-invalid-source (&mut s) (&mut data) 29 0 true)
          (when
            (= family 6)
            (udp-invalid-source (&mut s) (&mut data) 28 2 false))
          (set! udp-width 1)
          (set! udp-queued 1)
          (set! udp-canceled? false)
          (let
            [before-data data-calls]
            [before-peers peer-calls]
            [before-waits waits]
            (udp-packet-result
              (net.udp-receive-from!
                (&mut s)
                (buf.as-mut-bytes (&mut data))
                0
                1
                (net.NetLimits (net.NoDeadline) transfer-canceled? 10))
              1
              false
              (net.Peer (script-peer 40000)))
            (test.assert-true udp-canceled? "cancel became true inside receive")
            (test.assert-i64-eq
              data-calls
              (+ before-data 1)
              "committed receive is terminal")
            (test.assert-i64-eq
              peer-calls
              (+ before-peers 1)
              "committed receive does not preflight again")
            (test.assert-i64-eq
              waits
              before-waits
              "committed receive does not wait"))
          (match (net.udp-duplicate! (&mut s))
            [(UdpError _) (io.panic "duplicate UDP matrix socket")]
            [(UdpOk duplicate)
              (with
                ([copy duplicate net.cleanup-udp-socket])
                (let
                  [first (script-peer 40000)]
                  [second (script-peer 40001)]
                  [before connects]
                  (test.assert-true
                    (net.status-ok?
                      (net.udp-connect! (&mut s) first (net.default-limits)))
                    "UDP connect")
                  (expect-udp-peer (&mut copy) first)
                  (set! udp-queued 1)
                  (test.assert-true
                    (net.status-ok?
                      (net.udp-connect! (&mut copy) second (net.default-limits)))
                    "UDP reconnect")
                  (expect-udp-peer (&mut s) second)
                  (test.assert-i64-eq
                    connects
                    (+ before 2)
                    "one host connect per peer")
                  (expect-udp-error
                    (one-udp-attempt (&mut s) (&mut data) (net.Receive) 1 1)
                    (net.WouldBlock)
                    10035)
                  (udp-io-matrix (&mut copy) (&mut data) true)
                  (udp-options (&mut s) (&mut copy))))])))])
  (set! udp-family 0))

(define (script-limits) : net.NetLimits
  (net.NetLimits (net.Deadline 120) cancel-probe 32))

(define (connect-case
  [scenario : TcpScript]
  [expected-waits : i64]
  [queries : i64]) : unit
  (let
    [before connects]
    [options option-calls]
    [closed closes]
    (set! ticks 100)
    (set! waits 0)
    (set! script scenario)
    (set!
      stop-after-wait?
      (match scenario
        [(StopAfterWake) true]
        [_ false]))
    (match (net.tcp-stream-connect (script-adapter) (address) (script-limits))
      [(StreamOk stream)
        (net.cleanup-tcp-stream stream)
        (test.assert-true
          (match scenario
            [(or (Immediate) (Deferred) (LostWake)) true]
            [_ false])
          "unexpected connect success")]
      [(StreamError e)
        (test.assert-true
          (match scenario
            [(Refused)
              (and
                (= e.code 10061)
                (match e.kind
                  [(ConnectionRefused) true]
                  [_ false]))]
            [(or (BadSize) (BadSet) (MissingValue))
              (match e.kind
                [(AdapterCorrupt) true]
                [_ false])]
            [(StopAfterWake)
              (match e.kind
                [(Canceled) true]
                [_ false])]
            [(TimedAfterWake)
              (match e.kind
                [(TimedOut) true]
                [_ false])]
            [_ false])
          "connect terminal error")])
    (test.assert-i64-eq connects (+ before 1) "one connect per construction")
    (test.assert-i64-eq waits expected-waits "bounded select attempts")
    (test.assert-i64-eq option-calls (+ options queries) "SO_ERROR consumption")
    (test.assert-i64-eq closes (+ closed 1) "one construction close")))

(define (tcp-cases) : unit
  (test.assert-i64-eq
    (cast (tcp.transfer-length 2147483648) : i64)
    2147483647
    "long stream view")
  (test.assert-i64-eq
    (cast (tcp.transfer-length 8193) : i64)
    8193
    "exact Winsock prefix")
  (match (core.option-value (net.NoDelay) 1 1)
    [(OptionValue n) (test.assert-i64-eq n 1 "one-byte TCP_NODELAY")]
    [_ (io.panic "one-byte TCP_NODELAY")])
  (match (core.option-value (net.NoDelay) 1 2)
    [(Failed _) unit]
    [_ (io.panic "malformed TCP_NODELAY width")])
  (match (core.option-value (net.NoDelay) 2 4)
    [(Failed _) unit]
    [_ (io.panic "malformed TCP_NODELAY value")])
  (match (core.ready-result 2 1 4294967297 1 4294967297 4294967297)
    [(Complete) unit]
    [_ (io.panic "two memberships of one SOCKET")])
  (match (core.ready-result 1 0 0 1 1 4294967297)
    [(Failed _) unit]
    [_ (io.panic "foreign exception member")])
  (set! fault 0)
  (set! tick-step 0)
  (connect-case (Immediate) 0 0)
  (connect-case (Deferred) 1 1)
  (connect-case (LostWake) 3 1)
  (connect-case (Refused) 1 1)
  (connect-case (BadSet) 1 0)
  (connect-case (BadSize) 1 1)
  (connect-case (MissingValue) 1 1)
  (connect-case (StopAfterWake) 1 0)
  (connect-case (TimedAfterWake) 1 0)
  (set! ticks 100)
  (set! script (Partial))
  (with
    ([listener
        (match (net.tcp-listener-bind
          (script-adapter)
          (address)
          (script-limits))
          [(ListenerOk l) l]
          [_ (io.panic "script listener")])
        net.cleanup-tcp-listener])
    (let
      [closed closes]
      (set! script (BlockAccept))
      (match (net.tcp-listener-try-accept! (&mut listener))
        [(AcceptError e) (test.assert-i64-eq e.code 10035 "raw would-block")]
        [_ (io.panic "blocked accept")])
      (set! script (BadPeer))
      (match (net.tcp-listener-try-accept! (&mut listener))
        [(AcceptError e)
          (test.assert-true
            (match e.kind
              [(AdapterCorrupt) true]
              [_ false])
            "peer length")]
        [_ (io.panic "malformed peer accepted")])
      (set! script (InheritedPeer))
      (match (net.tcp-listener-try-accept! (&mut listener))
        [(AcceptError e)
          (test.assert-true
            (match e.kind
              [(Unavailable) true]
              [_ false])
            "already noninheritable")]
        [_ (io.panic "inherited accept")])
      (set! script (Partial))
      (set! fault startup-failure)
      (match (net.tcp-listener-try-accept! (&mut listener))
        [(AcceptError e)
          (test.assert-i64-eq e.code 10055 "accepted lease failed")]
        [_ (io.panic "missing accepted lease")])
      (let
        [before accepts]
        [before-waits waits]
        (set! fault startup-in-progress)
        (match (net.tcp-listener-accept! (&mut listener) (script-limits))
          [(AcceptError e)
            (test.assert-i64-eq
              e.code
              10036
              "accepted startup failure retained")]
          [_ (io.panic "accepted without startup lease")])
        (test.assert-i64-eq
          accepts
          (+ before 1)
          "no second accept after child setup")
        (test.assert-i64-eq
          waits
          before-waits
          "child setup failure does not wait"))
      (set! fault 0)
      (test.assert-i64-eq closes (+ closed 4) "provisional owners closed"))
    (set! script (AcceptRace))
    (set! accepts 0)
    (set! waits 0)
    (match (net.tcp-listener-accept! (&mut listener) (script-limits))
      [(AcceptError _) (io.panic "listener must survive")]
      [(AcceptOk incoming peer)
        (test.assert-i64-eq accepts 3 "retry accept only after readiness")
        (test.assert-i64-eq waits 2 "ready-to-would-block on accept")
        (set! script (Partial))
        (test.assert-i64-eq (net.socket-addr-port peer) 40000 "validated peer")
        (with
          ([stream incoming net.cleanup-tcp-stream])
          (let
            [bytes (buf.with-capacity 4)]
            [before data-calls]
            (set! bytes.len 4)
            (let
              [zero
                (net.tcp-stream-try-read!
                  (&mut stream)
                  (buf.as-mut-bytes (&mut bytes))
                  0
                  0)]
              (test.assert-true
                (and (net.status-ok? zero.status) (not zero.eof?))
                "empty read"))
            (test.assert-i64-eq data-calls before "no zero read host call")
            (let
              [peek
                (net.tcp-stream-try-peek!
                  (&mut stream)
                  (buf.as-mut-bytes (&mut bytes))
                  0
                  2)]
              (test.assert-true
                (and (= peek.count 1) (= (array-ref bytes.slots 0) 85))
                "MSG_PEEK"))
            (let
              [r
                (net.tcp-stream-read-exact!
                  (&mut stream)
                  (buf.as-mut-bytes (&mut bytes))
                  0
                  4
                  (script-limits))]
              (test.assert-true
                (and
                  (= r.count 4)
                  (net.status-ok? r.status)
                  (= (array-ref bytes.slots 3) 51))
                "exact short reads"))
            (let
              [w
                (net.tcp-stream-write-all!
                  (&mut stream)
                  (buf.as-bytes (& bytes))
                  0
                  4
                  (net.NetLimits (net.Deadline 120) cancel-probe 2))]
              (test.assert-true
                (and
                  (= w.count 2)
                  (match w.status
                    [(Err e)
                      (match e.kind
                        [(WorkExhausted) true]
                        [_ false])]
                    [_ false]))
                "partial all budget"))
            (set! script (ReadRace))
            (set! read-attempts 0)
            (set! waits 0)
            (let
              [r
                (net.tcp-stream-read!
                  (&mut stream)
                  (buf.as-mut-bytes (&mut bytes))
                  0
                  4
                  (script-limits))]
              (test.assert-true
                (and
                  (net.status-ok? r.status)
                  (= r.count 1)
                  (= waits 2)
                  (= read-attempts 4))
                "interrupt and two readiness races"))
            (set! script (ProgressAtExpiry))
            (let
              [r
                (net.tcp-stream-read!
                  (&mut stream)
                  (buf.as-mut-bytes (&mut bytes))
                  0
                  4
                  (script-limits))]
              (test.assert-true
                (and (net.status-ok? r.status) (= r.count 1) (= ticks 120))
                "positive read before deadline observation"))
            (set! ticks 100)
            (set! script (Zero))
            (test.assert-true
              (net.tcp-stream-try-read!
                (&mut stream)
                (buf.as-mut-bytes (&mut bytes))
                0
                4).eof?
              "positive recv EOF")
            (match (net.tcp-stream-try-write!
              (&mut stream)
              (buf.as-bytes (& bytes))
              0
              4).status
              [(Err e)
                (test.assert-true
                  (match e.kind
                    [(ZeroProgress) true]
                    [_ false])
                  "nonempty zero send")]
              [_ (io.panic "zero send")])
            (set! script (Reset))
            (match (net.tcp-stream-try-read!
              (&mut stream)
              (buf.as-mut-bytes (&mut bytes))
              0
              4).status
              [(Err e) (test.assert-i64-eq e.code 10054 "raw reset")]
              [_ (io.panic "reset")]))
          (match (net.tcp-stream-duplicate! (&mut stream))
            [(StreamError _) (io.panic "duplicate stream")]
            [(StreamOk copy)
              (with
                ([other copy net.cleanup-tcp-stream])
                (test.assert-true
                  (net.status-ok?
                    (net.tcp-stream-shutdown! (&mut stream) (net.ShutdownWrite)))
                  "shutdown")
                (test.assert-true
                  (net.status-ok? (net.tcp-stream-close! (&mut stream)))
                  "source close")
                (test.assert-true
                  (net.status-ok?
                    (net.tcp-stream-shutdown! (&mut other) (net.ShutdownWrite)))
                  "shared shutdown")
                (test.assert-i64-eq shutdowns 1 "no repeated native shutdown")
                (test.assert-true
                  (net.status-ok?
                    (net.tcp-stream-shutdown! (&mut other) (net.ShutdownBoth)))
                  "remaining read half")
                (test.assert-true
                  (net.status-ok?
                    (net.tcp-stream-shutdown! (&mut other) (net.ShutdownRead)))
                  "read already closed")
                (test.assert-i64-eq shutdowns 2 "both halves effective"))]))]))
  (test.assert-i64-eq startups cleanups "balanced TCP leases")
  (test.assert-i64-eq creates closes "balanced TCP descriptors")
  (set! script (DatagramOnly)))

(define (native-wait-table [table : ws.WinsockTable] [image : u64]) : ws.WinsockTable
  (set!
    table.cleanup
    (c-fn-check (ws.winsock-lookup-cleanup image (ffi.cstr "udp_test_cleanup"))))
  (set!
    table.close
    (c-fn-check (ws.winsock-lookup-close image (ffi.cstr "udp_test_close"))))
  (set!
    table.select
    (c-fn-check (ws.winsock-lookup-select image (ffi.cstr "udp_test_select"))))
  table)

(define (run-native-waits
  [table : ws.WinsockTable]
  [original : ws.WinsockTable]) : unit
  (set! select-provider (NativeSelect original))
  (unsafe
    (ws.winsock-write-published-table! table))
  (native-wait-case false)
  (native-wait-case true)
  (set! select-provider (ScriptedSelect))
  (set! waits 0)
  (set! closes 0)
  (set! cleanups 0)
  unit)

(define (transfer-cases) : unit
  (set! fault 0)
  (set! udp-family 0)
  (set! script (Immediate))
  (conformance.run-tcp-transfers (script-adapter) (address))
  (set! script (DatagramOnly))
  (conformance.run-udp-transfers (script-adapter) (address)))

(define (main) : i64
  (cfg
    windows
    (let
      [req (net.request (net.Create) (net.Datagram) -1)]
      [cold (udp.dispatch 0 req (buf.new))]
      (test.assert-i64-eq cold.calls 0 "unprepared dispatch cannot load DLL")
      (match cold.step
        [(Failed e)
          (match e.kind
            [(Unavailable) unit]
            [_ (io.panic "cold dispatch kind")])]
        [_ (io.panic "unprepared dispatch initialized Winsock")])
      (let
        [prepared (udp.adapter)]
        (test.assert-i64-eq
          (unsafe
            (atomic-load (ptr-addr-of ws.winsock-publication-state)))
          2
          "adapter prepares all exports")
        (set! req.limits (net.NetLimits (net.NoDeadline) net.never-canceled 1))
        (let
          [warm (prepared.dispatch prepared.context req (buf.new))]
          (test.assert-i64-eq warm.calls 1 "one startup work unit")
          (match warm.step
            [(Failed e)
              (match e.kind
                [(WorkExhausted) unit]
                [_ (io.panic "warm budget")])]
            [_ (io.panic "one-unit bind published")]))))
    unit)
  (match (ws.winsock-acquire)
    [(WinsockAcquireErr _) (io.panic "acquire Winsock")]
    [(WinsockAcquired owner)
      (with
        ([lease owner ws.cleanup-winsock-lease])
        (match (unsafe
          (ws.winsock-table-for-lease (& lease)))
          [(WinsockTableErr _) (io.panic "table")]
          [(WinsockTableOk original)
            (let
              [image : u64 (image-module (ptr-null : (Ptr u16)))]
              [table : ws.WinsockTable (native-wait-table original image)]
              (run-native-waits table original)
              (set!
                table.startup
                (c-fn-check
                  (ws.winsock-lookup-startup
                    image
                    (ffi.cstr "udp_test_startup"))))
              (set!
                table.socket
                (c-fn-check
                  (ws.winsock-lookup-socket image (ffi.cstr "udp_test_socket"))))
              (set!
                table.ioctl
                (c-fn-check
                  (ws.winsock-lookup-ioctl image (ffi.cstr "udp_test_ioctl"))))
              (set!
                table.set-option
                (c-fn-check
                  (ws.winsock-lookup-set-option image (ffi.cstr "udp_test_set"))))
              (set!
                table.bind
                (c-fn-check
                  (ws.winsock-lookup-bind image (ffi.cstr "udp_test_bind"))))
              (set!
                table.peer-name
                (c-fn-check
                  (ws.winsock-lookup-peer-name image (ffi.cstr "udp_test_peer"))))
              (set!
                table.receive-from
                (c-fn-check
                  (ws.winsock-lookup-receive-from
                    image
                    (ffi.cstr "udp_test_receive"))))
              (set!
                table.send-to
                (c-fn-check
                  (ws.winsock-lookup-send-to image (ffi.cstr "udp_test_send"))))
              (set!
                table.get-option
                (c-fn-check
                  (ws.winsock-lookup-get-option image (ffi.cstr "udp_test_get"))))
              (set!
                table.duplicate-socket
                (c-fn-check
                  (ws.winsock-lookup-duplicate-socket
                    image
                    (ffi.cstr "udp_test_duplicate"))))
              (set!
                table.last-error
                (c-fn-check
                  (ws.winsock-lookup-last-error
                    image
                    (ffi.cstr "udp_test_error"))))
              (unsafe
                (ws.winsock-write-published-table! table))
              (run-cases)
              (resolver-cancellation)
              (set!
                table.connect
                (c-fn-check
                  (ws.winsock-lookup-connect
                    image
                    (ffi.cstr "tcp_test_connect"))))
              (set!
                table.listen
                (c-fn-check
                  (ws.winsock-lookup-listen image (ffi.cstr "tcp_test_listen"))))
              (set!
                table.accept
                (c-fn-check
                  (ws.winsock-lookup-accept image (ffi.cstr "tcp_test_accept"))))
              (set!
                table.receive
                (c-fn-check
                  (ws.winsock-lookup-receive image (ffi.cstr "tcp_test_read"))))
              (set!
                table.send
                (c-fn-check
                  (ws.winsock-lookup-send image (ffi.cstr "tcp_test_write"))))
              (set!
                table.shutdown
                (c-fn-check
                  (ws.winsock-lookup-shutdown
                    image
                    (ffi.cstr "tcp_test_shutdown"))))
              (unsafe
                (ws.winsock-write-published-table! table))
              (udp-transfer-matrix 4)
              (udp-transfer-matrix 6)
              (tcp-cases)
              (resolver-connect-ownership)
              (transfer-cases)
              (unsafe
                (ws.winsock-write-published-table! original)))]))])
  42)