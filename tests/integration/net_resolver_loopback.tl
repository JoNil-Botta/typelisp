;# A scripted DNS peer on 127.0.0.1. Both protocols use the same ephemeral port.
(import net_connect_loopback as connect_case)
(import stdlib.atomic)
(cfg (not windows) (import stdlib.fs))
(import stdlib.net.connect)
(import stdlib.byte_buf)
(cfg windows (import stdlib.io))
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.dns.wire)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(cfg (not windows) (import stdlib.net.resolver_linux as native))
(cfg windows (import stdlib.net.resolver_windows as native))
(cfg (not windows) (import stdlib.net.resolver_windows as windows_factory))
(cfg (not windows) (import stdlib.net.resolver_config_linux as sources))
(cfg windows (import stdlib.net.resolver_config_windows as sources))
(import stdlib.net.resolver_policy as policy)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))
(import stdlib.string)
(import stdlib.thread)
(import stdlib.time)

; Only atomics cross threads. Slot 0 publishes the port (or -1 on failure),
; slot 1 cancels the peer, and slot 2 cancels a call after the first datagram.
(define control : atomic.AtomicI64Buffer
  (atomic.i64-buffer 3))

(define (stop-server?) : bool
  (!= (atomic.atomic-i64-load (& control) 1) 0))

(define (stop-client?) : bool
  (!= (atomic.atomic-i64-load (& control) 2) 0))

(defenum Reply
  (Address)
  (LoopbackAddress)
  (ShortLived)
  (UnrelatedFirst)
  (Truncated)
  (ClippedWithoutTc)
  (Absent)
  (Empty)
  (FormatError)
  (Drop)
  (Cancel)
  (Garbage)
  (Alias))

(define (buffer [length : i64]) : byte_buf.ByteBuf
  (byte_buf.from-array (__tl_make-array u8 length)))

; Validate the complete outbound query, including question, class, EDNS flag and size.
; The expected message uses the unpredictable ID from these first two bytes.
(define (response
  [input : (& bytes)]
  [name : (& str)]
  [qtype : u16]
  [edns? : bool]
  [kind : Reply]) : byte_buf.ByteBuf
  (when (< (byte_buf.bytes-length input) 2) (return (byte_buf.new)))
  (let
    [id (wire.u16-at input 0)]
    [question
      (match (wire.encode-query name qtype id true edns?)
        [(DnsQueryOk q) q]
        [_ (return (byte_buf.new))])]
    (unless
      (= question.len (byte_buf.bytes-length input))
      (return (byte_buf.new)))
    (for [i (iterator.range 0 question.len)]
      (unless
        (= (byte_buf.ref (& question) i) (byte_buf.bytes-ref input i))
        (return (byte_buf.new))))
    (let
      [out
        (match (wire.encode-query name qtype id true false)
          [(DnsQueryOk q) q]
          [_ (return (byte_buf.new))])]
      (set!
        (array-ref out.slots 2)
        (if (= kind (Truncated))
          0x83
          0x81))
      (set!
        (array-ref out.slots 3)
        (match kind
          [(Absent) 0x83]
          [(FormatError) 0x81]
          [_ 0x80]))
      (match kind
        [(Truncated)
          ; Force kernel truncation as well as a matched DNS TC header.
          (while (< out.len 1300)
            (set! out (byte_buf.push out 0)))
          out]
        [(ClippedWithoutTc)
          ; The bytes fitting the receive window are a valid NODATA message.
          ; Only MSG_TRUNC reveals that accepting this prefix would be wrong.
          (let
            [capacity : i64
              (if edns?
                1232
                512)]
            (set! (array-ref out.slots 11) 1)
            (set! out (byte_buf.push out 0))
            (set! out (wire.push-u16 (wire.push-u16 out 65280) 1))
            (set! out (wire.push-u16 (wire.push-u16 out 0) 0))
            (let
              [padding (- capacity (+ out.len 2))]
              (set! out (wire.push-u16 out padding)))
            (while (< out.len capacity)
              (set! out (byte_buf.push out 0)))
            (match (wire.decode-response (byte_buf.as-bytes (& out)))
              [(DnsComplete _) (byte_buf.push out 0)]
              [_ (byte_buf.new)]))]
        [(or (Address) (LoopbackAddress) (ShortLived) (UnrelatedFirst) (Alias)
             (Garbage))
          (set! (array-ref out.slots 7) 1)
          (set! out (wire.push-u16 out 0xc00c))
          (when (= kind (Garbage)) (return out))
          (set!
            out
            (wire.push-u16
              out
              (if (= kind (Alias))
                5
                (cast qtype : i64))))
          (set! out (wire.push-u16 out 1))
          (set!
            out
            (wire.push-u16
              (wire.push-u16 out 0)
              (if (= kind (ShortLived))
                1
                60)))
          (when
            (= kind (Alias))
            (match (wire.parse-name "target.test.")
              [(DnsNameOk target)
                (set! out (wire.push-u16 out target.len))
                (for [i (iterator.range 0 target.len)]
                  (set! out (byte_buf.push out (array-ref target.octets i))))
                (return out)]
              [_ (return (byte_buf.new))]))
          (let
            [loopback? (= kind (LoopbackAddress))]
            (if (= qtype 1)
              (if loopback?
                (wire.push-u16 (wire.push-u16 (wire.push-u16 out 4) 0x7f00) 1)
                (wire.push-u16
                  (wire.push-u16 (wire.push-u16 out 4) 0xc000)
                  0x0207))
              (begin
                (set! out (wire.push-u16 out 16))
                (set!
                  out
                  (if loopback?
                    (wire.push-u16 (wire.push-u16 out 0) 0)
                    (wire.push-u16 (wire.push-u16 out 0x2001) 0xdb8)))
                (for [_i (iterator.range 0 5)]
                  (set! out (wire.push-u16 out 0)))
                (wire.push-u16
                  out
                  (if loopback?
                    1
                    7)))))]
        [_ out]))))

(define (loopback [port : i64]) : net.SocketAddr
  (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port)))

(define (local-peer? [peer : net.SocketAddr]) : bool
  (and
    (> (net.socket-addr-port peer) 0)
    (ip.ip-eq?
      (& (net.socket-addr-ip peer))
      (& (net.socket-addr-ip (loopback 0))))))

(defenum Pending
  (Received net.SocketAddr byte_buf.ByteBuf)
  (InvalidQuery))

(define (receive
  [socket : (&mut net.UdpSocket)]
  [limits : net.NetLimits]
  [name : (& str)]
  [qtype : u16]
  [edns? : bool]
  [kind : Reply]) : Pending
  (let
    [buf (buffer 1232)]
    [r
      (net.udp-receive-from!
        socket
        (byte_buf.as-mut-bytes (&mut buf))
        0
        1232
        limits)]
    (unless
      (and (net.status-ok? r.status) (not r.truncated?))
      (return (InvalidQuery)))
    (match r.peer
      [(NoPeer) (InvalidQuery)]
      [(Peer peer)
        (unless (local-peer? peer) (return (InvalidQuery)))
        (let
          [out
            (response
              (byte_buf.bytes-slice-view (byte_buf.as-bytes (& buf)) 0 r.count)
              name
              qtype
              edns?
              kind)]
          (if (= out.len 0)
            (InvalidQuery)
            (Received peer out)))])))

(define (send-packet
  [socket : (&mut net.UdpSocket)]
  [limits : net.NetLimits]
  [peer : net.SocketAddr]
  [out : (& byte_buf.ByteBuf)]) : bool
  (let
    [sent
      (net.udp-send-to! socket (byte_buf.as-bytes out) 0 out.len peer limits)]
    (and (net.status-ok? sent.status) (= sent.count out.len))))

; Each rejected packet carries a different address from the real answer.
(define (unrelated-first
  [socket : (&mut net.UdpSocket)]
  [limits : net.NetLimits]
  [peer : net.SocketAddr]
  [answer : (& byte_buf.ByteBuf)]) : bool
  (let
    [other (byte_buf.from-bytes (byte_buf.as-bytes answer))]
    (set! (array-ref other.slots (- other.len 1)) 99)
    (match (net.udp-bind (sockets.adapter) (loopback 0) limits)
      [(UdpError _) (return false)]
      [(UdpOk sock)
        (with
          ([wrong sock net.cleanup-udp-socket])
          (unless
            (send-packet (&mut wrong) limits peer (& other))
            (return false)))])
    (set! (array-ref other.slots 0) (bit-xor (byte_buf.ref answer 0) 1))
    (unless (send-packet socket limits peer (& other)) (return false))
    (set! (array-ref other.slots 0) (byte_buf.ref answer 0))
    (set! (array-ref other.slots 13) 122)
    (send-packet socket limits peer (& other))))

(define (udp-turn
  [socket : (&mut net.UdpSocket)]
  [limits : net.NetLimits]
  [name : (& str)]
  [qtype : u16]
  [edns? : bool]
  [kind : Reply]) : bool
  (match (receive socket limits name qtype edns? kind)
    [(InvalidQuery) false]
    [(Received peer out)
      (match kind
        [(Cancel)
          (atomic.atomic-i64-store! (& control) 2 1)
          true]
        [(Drop) true]
        [(UnrelatedFirst)
          (and
            (unrelated-first socket limits peer (& out))
            (send-packet socket limits peer (& out)))]
        [_ (send-packet socket limits peer (& out))])]))

; Require both queries to arrive before answering either of them.
(define (overlapping [socket : (&mut net.UdpSocket)] [limits : net.NetLimits]) : bool
  (match (receive socket limits "overlap.test." 1 true (Address))
    [(InvalidQuery) false]
    [(Received first a)
      (match (receive socket limits "overlap.test." 1 true (Address))
        [(InvalidQuery) false]
        [(Received second b)
          (and
            (!= (net.socket-addr-port first) (net.socket-addr-port second))
            (send-packet socket limits second (& b))
            (send-packet socket limits first (& a)))])]))

(define (cache-name [index : i64]) : String
  (string.concat3 "cache" (string.int->string index) ".test."))

(define (fill-cache [socket : (&mut net.UdpSocket)] [limits : net.NetLimits]) : bool
  (for [i (iterator.range 0 257)]
    (let
      [name (cache-name i)]
      (unless (udp-turn socket limits (& name) 1 true (Address)) (return false))))
  true)

(defenum Frame
  (Complete)
  (Zero)
  (ShortPrefix)
  (ShortPayload)
  (MaxPrefix))

(define (tcp-answer
  [socket : (&mut net.TcpStream)]
  [limits : net.NetLimits]
  [name : (& str)]
  [qtype : u16]
  [frame : Frame]) : bool
  (let
    [buf (buffer 1232)]
    (unless
      (net.status-ok?
        (net.tcp-stream-read-exact!
          socket
          (byte_buf.as-mut-bytes (&mut buf))
          0
          2
          limits).status)
      (return false))
    (let
      [n (cast (wire.u16-at (byte_buf.as-bytes (& buf)) 0) : i64)]
      (unless (and (> n 0) (<= n buf.len)) (return false))
      (unless
        (net.status-ok?
          (net.tcp-stream-read-exact!
            socket
            (byte_buf.as-mut-bytes (&mut buf))
            0
            n
            limits).status)
        (return false))
      (let
        [out
          (response
            (byte_buf.bytes-slice-view (byte_buf.as-bytes (& buf)) 0 n)
            name
            qtype
            true
            (Address))]
        [prefix
          (wire.push-u16
            (byte_buf.new)
            (match frame
              [(Zero) 0]
              [(MaxPrefix) 65535]
              [_ out.len]))]
        (when (= out.len 0) (return false))
        (for [i
          (iterator.range
            0
            (if (= frame (ShortPrefix))
              1
              2))]
          (unless
            (net.status-ok?
              (net.tcp-stream-write-all!
                socket
                (byte_buf.as-bytes (& prefix))
                i
                1
                limits).status)
            (return false)))
        (when (or (= frame (ShortPrefix)) (= frame (Zero))) (return true))
        (net.status-ok?
          (net.tcp-stream-write-all!
            socket
            (byte_buf.as-bytes (& out))
            0
            (if (= frame (ShortPayload))
              (- out.len 1)
              out.len)
            limits).status)))))

(define (fallback
  [udp : (&mut net.UdpSocket)]
  [tcp : (&mut net.TcpListener)]
  [limits : net.NetLimits]
  [name : (& str)]
  [qtype : u16]
  [frame : Frame]) : bool
  (and
    (udp-turn udp limits name qtype true (Truncated))
    (match (net.tcp-listener-accept! tcp limits)
      [(AcceptOk stream peer)
        (with
          ([s stream net.cleanup-tcp-stream])
          (and (local-peer? peer) (tcp-answer (&mut s) limits name qtype frame)))]
      [_ false])))

; Both resolver rounds must see the same bad frame to return MalformedResponse.
(define (bad-frames
  [udp : (&mut net.UdpSocket)]
  [tcp : (&mut net.TcpListener)]
  [limits : net.NetLimits]) : bool
  (let
    [frames (array (Zero) (ShortPrefix) (ShortPayload) (MaxPrefix))]
    (for [i (iterator.range 0 4)]
      (for [_round (iterator.range 0 2)]
        (unless
          (fallback udp tcp limits "frame.test." 1 (array-ref frames i))
          (return false))))
    true))

(define (serve
  [udp : (&mut net.UdpSocket)]
  [tcp : (&mut net.TcpListener)]
  [limits : net.NetLimits]) : bool
  (and
    (udp-turn udp limits "connect.test." 1 true (LoopbackAddress))
    (udp-turn udp limits "connect.test." 28 true (LoopbackAddress))
    (udp-turn udp limits "connect-timeout.test." 1 true (Drop))
    (udp-turn udp limits "dual.test." 1 true (Address))
    (fallback udp tcp limits "dual.test." 28 (Complete))
    (udp-turn udp limits "tuple.test." 1 true (UnrelatedFirst))
    (overlapping udp limits)
    (udp-turn udp limits "missing.test." 1 true (Absent))
    (udp-turn udp limits "empty.test." 28 true (Empty))
    (udp-turn udp limits "alias.test." 1 true (Alias))
    (udp-turn udp limits "target.test." 1 true (Address))
    (udp-turn udp limits "edns.test." 1 true (FormatError))
    (udp-turn udp limits "edns.test." 1 false (Address))
    (udp-turn udp limits "retry.test." 1 true (Drop))
    (udp-turn udp limits "retry.test." 1 true (Address))
    (udp-turn udp limits "bad.test." 1 true (Garbage))
    (udp-turn udp limits "bad.test." 1 true (Garbage))
    (udp-turn udp limits "clipped.test." 1 true (ClippedWithoutTc))
    (udp-turn udp limits "clipped.test." 1 true (FormatError))
    (udp-turn udp limits "clipped.test." 1 false (ClippedWithoutTc))
    (bad-frames udp tcp limits)
    (udp-turn udp limits "ttl.test." 1 true (ShortLived))
    (udp-turn udp limits "timeout.test." 1 true (Drop))
    (udp-turn udp limits "timeout.test." 1 true (Drop))
    (fill-cache udp limits)
    (udp-turn udp limits "cancel.test." 1 true (Cancel))))

; A port taken from one protocol's allocator can fall in the other protocol's
; excluded range (WSAEACCES under Windows Hyper-V/WinNAT), and Windows hands
; out nearby ports on consecutive binds. Alternating which protocol picks the
; port keeps one allocator's excluded run from exhausting every attempt.
; A refused bind yields a retry code naming the bind and the error: 6/7 when
; the second bind is refused and 8/9 when the first is, PermissionDenied/AddressInUse.
(define (retry-code [e : net.NetError] [base : i64] [fatal : i64]) : i64
  (cond
    [(= e.kind (PermissionDenied)) base]
    [(= e.kind (AddressInUse)) (+ base 1)]
    [else fatal]))

(define (retry-code? [code : i64]) : bool
  (and (>= code 6) (<= code 9)))

(define (publish-and-serve
  [udp : (&mut net.UdpSocket)]
  [tcp : (&mut net.TcpListener)]
  [port : i64]
  [limits : net.NetLimits]) : i64
  (when (<= port 0) (return 3))
  (atomic.atomic-i64-store! (& control) 0 port)
  (if (serve udp tcp limits)
    42
    5))

; Each attempt returns a retry code or the worker's exit code.
(define (tcp-then-udp [api : net.NetAdapter] [limits : net.NetLimits]) : i64
  (match (net.tcp-listener-bind api (loopback 0) limits)
    [(ListenerError e) (retry-code e 8 1)]
    [(ListenerOk listener)
      (with
        ([tcp listener net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut tcp))
          [(AddressError _) 2]
          [(Address endpoint)
            (match (net.udp-bind api endpoint limits)
              [(UdpError e) (retry-code e 6 4)]
              [(UdpOk socket)
                (with
                  ([udp socket net.cleanup-udp-socket])
                  (publish-and-serve
                    (&mut udp)
                    (&mut tcp)
                    (net.socket-addr-port endpoint)
                    limits))])]))]))

(define (udp-then-tcp [api : net.NetAdapter] [limits : net.NetLimits]) : i64
  (match (net.udp-bind api (loopback 0) limits)
    [(UdpError e) (retry-code e 8 4)]
    [(UdpOk socket)
      (with
        ([udp socket net.cleanup-udp-socket])
        (match (net.udp-local-address! (&mut udp))
          [(AddressError _) 2]
          [(Address endpoint)
            (match (net.tcp-listener-bind api endpoint limits)
              [(ListenerError e) (retry-code e 6 1)]
              [(ListenerOk listener)
                (with
                  ([tcp listener net.cleanup-tcp-listener])
                  (publish-and-serve
                    (&mut udp)
                    (&mut tcp)
                    (net.socket-addr-port endpoint)
                    limits))])]))]))

(define (bind-and-serve [deadline : i64]) : i64
  (let
    [limits (net.NetLimits (net.Deadline deadline) stop-server? 2048)]
    [api (sockets.adapter)]
    [last : i64 6]
    (for [i (iterator.range 0 64)]
      (let
        [code
          (if (= (% i 2) 0)
            (tcp-then-udp api limits)
            (udp-then-tcp api limits))]
        (unless (retry-code? code) (return code))
        (set! last code)))
    last))

(define (worker [deadline : i64]) : i64
  (let
    [code (bind-and-serve deadline)]
    (when
      (= (atomic.atomic-i64-load (& control) 0) 0)
      (atomic.atomic-i64-store!
        (& control)
        0
        (if (> code 0)
          (- 0 code)
          -1)))
    code))

(define (snapshot [port : i64]) : config.ResolverConfigResult
  (let
    [servers
      (array
        (config.Nameserver (ip.V4 (ip.ipv4 127 0 0 1)) (cast port : u16) 0))]
    [suffixes (array "test.")]
    (config.from-explicit
      (& servers)
      (& suffixes)
      (byte_buf.str-as-bytes "192.0.2.7 local.test\n")
      1000)))

(define (run
  [s : (&mut native.Resolver)]
  [name : (& str)]
  [family : policy.FamilyPolicy]
  [deadline : i64]
  [work : i64]) : resolver.ResolveResult
  (native.resolve! s name (resolver.Request family deadline work) stop-client?))

(define (single? [result : resolver.ResolveResult] [expected : ip.IpAddr]) : bool
  (match result
    [(Resolved addresses)
      (and
        (= addresses.len 1)
        (ip.ip-eq? (policy.address-ref (& addresses) 0) (& expected)))]
    [_ false]))

(define (dual? [result : resolver.ResolveResult]) : bool
  (match result
    [(Resolved addresses)
      (and
        (= addresses.len 2)
        (ip.ip-eq?
          (policy.address-ref (& addresses) 0)
          (& (ip.V4 (ip.ipv4 192 0 2 7))))
        (ip.ip-eq?
          (policy.address-ref (& addresses) 1)
          (& (ip.V6 (ip.ipv6 0x2001 0xdb8 0 0 0 0 0 7)))))]
    [_ false]))

(define (parallel-client [deadline : i64]) : i64
  (let
    [port (atomic.atomic-i64-load (& control) 0)]
    (match (native.open (snapshot port))
      [(OpenFailed _) 1]
      [(Opened s)
        (unless
          (single?
            (run (&mut s) "overlap.test." (OnlyV4) deadline 1)
            (ip.V4 (ip.ipv4 192 0 2 7)))
          (return 2))
        (match (native.reload! (&mut s) (snapshot port))
          [(Reloaded) 42]
          [_ 3])])))

(define (both-clients [s : (&mut native.Resolver)] [deadline : i64]) : bool
  (match (unsafe
    (thread.spawn parallel-client deadline))
    [(ThreadSpawnErr _) false]
    [(ThreadSpawnOk handle)
      (let
        [ok?
          (single?
            (run s "overlap.test." (OnlyV4) deadline 1)
            (ip.V4 (ip.ipv4 192 0 2 7)))]
        [other
          (thread.join-result-value-or
            (unsafe
              (thread.join handle))
            -1)]
        (and ok? (= other 42)))]))

(define (cache-miss?
  [s : (&mut native.Resolver)]
  [name : (& str)]
  [deadline : i64]) : bool
  (match (run s name (OnlyV4) deadline 0)
    [(ResolveFailed (LimitExceeded)) true]
    [_ false]))

(define (eviction [s : (&mut native.Resolver)] [deadline : i64]) : bool
  (let
    [v4 (ip.V4 (ip.ipv4 192 0 2 7))]
    (for [i (iterator.range 0 257)]
      (let
        [name (cache-name i)]
        (unless
          (single? (run s (& name) (OnlyV4) deadline 1) v4)
          (return false))))
    (and
      (cache-miss? s "cache0.test." deadline)
      (single? (run s "cache1.test." (OnlyV4) deadline 0) v4))))

(cfg
  (not windows)
  (define (config-source [source : config.ConfigSource]) : sources.ConfigBytesResult
    (match source
      [(ConfigHosts)
        (sources.ConfigBytesOk
          (byte_buf.from-bytes
            (byte_buf.str-as-bytes "192.0.2.9 replaced.test\n")))]
      [(ConfigResolv) (sources.ConfigBytesOk (byte_buf.new))]
      [_ (sources.ConfigBytesErr (sources.unavailable source 5))])))

(cfg
  (not windows)
  (define (unavailable-source [source : config.ConfigSource]) : sources.ConfigBytesResult
    (if (= source (ConfigResolv))
      (sources.ConfigBytesErr (sources.unavailable source 13))
      (config-source source))))

(define (replacement [fail? : bool]) : config.ResolverConfigResult
  (cfg
    windows
    (sources.load-with
      (lambda () : config.HostsSnapshotResult
        (config.parse-hosts (byte_buf.str-as-bytes "192.0.2.9 replaced.test\n")))
      (lambda ([hosts : config.HostsSnapshot]) : config.ResolverConfigResult
        (if fail?
          (sources.load-adapters
            hosts
            (lambda ([_words : (&mut (__tl_dyn-array u64))]
              [_size : (&mut u32)]) : u32
              232))
          (config.ResolverConfigOk (config.from-hosts hosts)))))
    (if fail?
      (sources.load-with-source unavailable-source)
      (sources.load-with-source config-source))))

; Leave completed connections on a private listener's accept queue.
; Once that queue is full, a subsequent connection waits
; past its deadline without depending on an external route or packet loss.
(define (connect-timeout! [s : (&mut native.Resolver)] [deadline : i64]) : bool
  (let
    [limits (net.NetLimits (net.Deadline deadline) net.never-canceled 1024)]
    (match (net.tcp-listener-bind (sockets.adapter) (loopback 0) limits)
      [(ListenerError _) false]
      [(ListenerOk sock)
        (with
          ([listener sock net.cleanup-tcp-listener])
          (let
            [port
              (net.socket-addr-port
                (connect_case.address
                  (net.tcp-listener-local-address! (&mut listener))))]
            (for [i (iterator.range 0 (+ net.listener-backlog 2))]
              (let
                [expiry (+ (sockets.now-ms 0) 250)]
                (match (native.resolve-and-connect!
                  s
                  "127.0.0.1"
                  (cast port : u16)
                  (connect.Request (OnlyV4) expiry 1024 1)
                  net.never-canceled)
                  [(Connected stream _) (net.cleanup-tcp-stream stream)]
                  [(Stopped (TimedOut) log)
                    (return
                      (and
                        (> i 0)
                        (= log.count 1)
                        (>= (sockets.now-ms 0) expiry)
                        (match log.last
                          [(Failed (TimedOut)) true]
                          [_ false])))]
                  [_ (return false)])))
            false))])))

(cfg
  (not windows)
  (define (open-fds) : i64
    (match (fs.try-read-dir "/proc/self/fd")
      [(OkIoStringVector names) (fs.string-vector-len (& names))]
      [_ -1])))

(define (client [port : i64] [deadline : i64]) : i64
  (let
    [s
      (match (native.open (snapshot port))
        [(Opened state) state]
        [_ (return 10)])]
    [v4 (ip.V4 (ip.ipv4 192 0 2 7))]
    (let
      [baseline (cfg windows 0 (open-fds))]
      (when (< baseline 0) (return 43))
      (connect_case.exercise! (&mut s) (sockets.adapter) deadline)
      (let
        [expiry (+ (sockets.now-ms 0) 250)]
        (match (native.resolve-and-connect!
          (&mut s)
          "connect-timeout.test."
          443
          (connect.Request (OnlyV4) expiry 1024 2)
          net.never-canceled)
          [(Stopped (TimedOut) attempts)
            (unless
              (and (= attempts.count 0) (>= (sockets.now-ms 0) expiry))
              (return 44))]
          [(Connected stream _)
            (net.cleanup-tcp-stream stream)
            (return 45)]
          [(Stopped _ _) (return 45)]))
      (unless (connect-timeout! (&mut s) deadline) (return 47))
      (cfg (not windows) (unless (= (open-fds) baseline) (return 46))))
    (unless
      (single? (run (&mut s) "local.test." (OnlyV4) deadline 0) v4)
      (return 11))
    (unless
      (single?
        (run (&mut s) "localhost" (OnlyV4) deadline 0)
        (ip.V4 (ip.ipv4 127 0 0 1)))
      (return 12))
    (unless (dual? (run (&mut s) "dual" (V4ThenV6) deadline 3)) (return 13))
    (unless
      (dual? (run (&mut s) "dual.test." (V4ThenV6) deadline 0))
      (return 14))
    (unless
      (single? (run (&mut s) "tuple.test." (OnlyV4) deadline 1) v4)
      (return 24))
    (unless (both-clients (&mut s) deadline) (return 25))
    (match (run (&mut s) "missing.test." (OnlyV4) deadline 1)
      [(ResolveFailed (NotFound)) unit]
      [_ (return 15)])
    (match (run (&mut s) "empty.test." (OnlyV6) deadline 1)
      [(ResolveFailed (NoData)) unit]
      [_ (return 16)])
    (unless
      (single? (run (&mut s) "alias.test." (OnlyV4) deadline 2) v4)
      (return 17))
    (unless
      (single? (run (&mut s) "edns.test." (OnlyV4) deadline 2) v4)
      (return 18))
    (unless
      (single? (run (&mut s) "retry.test." (OnlyV4) deadline 2) v4)
      (return 19))
    (match (run (&mut s) "bad.test." (OnlyV4) deadline 2)
      [(ResolveFailed (MalformedResponse)) unit]
      [_ (return 20)])
    (match (run (&mut s) "clipped.test." (OnlyV4) deadline 3)
      [(ResolveFailed (MalformedResponse)) unit]
      [_ (return 41)])
    (for [_i (iterator.range 0 4)]
      (match (run (&mut s) "frame.test." (OnlyV4) deadline 4)
        [(ResolveFailed (MalformedResponse)) unit]
        [_ (return 26)]))
    (unless
      (single? (run (&mut s) "ttl.test." (OnlyV4) deadline 1) v4)
      (return 27))
    (unless
      (single? (run (&mut s) "ttl.test." (OnlyV4) deadline 0) v4)
      (return 28))
    (match (run (&mut s) "timeout.test." (OnlyV4) deadline 2)
      [(ResolveFailed (Timeout)) unit]
      [_ (return 29)])
    (unless (cache-miss? (&mut s) "ttl.test." deadline) (return 33))
    (unless (eviction (&mut s) deadline) (return 34))
    (match (run (&mut s) "cancel.test." (OnlyV4) deadline 2)
      [(ResolveFailed (Canceled)) unit]
      [_ (return 21)])
    (atomic.atomic-i64-store! (& control) 2 0)
    (match (native.reload! (&mut s) (snapshot 0))
      [(ReloadFailed (ConfigMalformed _)) unit]
      [_ (return 35)])
    (unless
      (single? (run (&mut s) "cache1.test." (OnlyV4) deadline 0) v4)
      (return 36))
    ; The hosts read succeeds, then the platform nameserver source fails.
    (match (native.reload! (&mut s) (replacement true))
      [(ReloadFailed (ConfigUnavailable error))
        (unless
          (and
            (=
              error.source
              (cfg windows (config.ConfigAdapters) (config.ConfigResolv)))
            (= error.host-code (cfg windows 232 13)))
          (return 37))]
      [_ (return 38)])
    (unless
      (single? (run (&mut s) "cache1.test." (OnlyV4) deadline 0) v4)
      (return 39))
    (match (native.reload! (&mut s) (snapshot port))
      [(Reloaded) unit]
      [_ (return 22)])
    (unless (cache-miss? (&mut s) "cache1.test." deadline) (return 23))
    (match (native.reload! (&mut s) (replacement false))
      [(Reloaded) unit]
      [_ (return 22)])
    (unless
      (single?
        (run (&mut s) "replaced.test." (OnlyV4) deadline 0)
        (ip.V4 (ip.ipv4 192 0 2 9)))
      (return 40))
    (match (run (&mut s) "cache1.test." (OnlyV4) deadline 0)
      [(ResolveFailed (NoServers)) 42]
      [_ 23])))

(define (await-port [deadline : i64]) : i64
  (while true
    (let
      [port (atomic.atomic-i64-load (& control) 0)]
      (when (!= port 0) (return port)))
    (let
      [now (sockets.now-ms 0)]
      (when (< now 0) (return -101))
      (when (>= now deadline) (return -100)))
    (match (time.sleep-ms 1)
      [(time.OkTimeUnit) unit]
      [(time.ErrTimeUnit _) (return -102)]))
  -1)

; The PE audit exercises the normal loopback path. Keep both system factory
; entry points visible to the linker behind an explicit runtime mode.
(cfg
  windows
  (define (system-factories) : i64
    (match (native.open-system)
      [(OpenFailed _) 1]
      [(Opened state)
        (match (native.reload-system! (&mut state))
          [(Reloaded) 42]
          [(ReloadFailed _) 2])])))

(cfg
  (not windows)
  (define (unsupported-factory? [deadline : i64]) : bool
    (match (windows_factory.open (snapshot 53))
      [(Opened state)
        (match (windows_factory.resolve!
          (&mut state)
          "network.test."
          (resolver.Request (OnlyV4) deadline 3)
          net.never-canceled)
          [(ResolveFailed (TransportUnavailable (SocketError error)))
            (and
              (= error.kind (UnsupportedTarget))
              (= error.domain (NoHostCode)))]
          [_ false])]
      [_ false])))

(define (main) : i64
  (cfg
    windows
    (when
      (and
        (= (io.arg-count) 2)
        (let
          [mode (io.arg 1)]
          (string.eq (& mode) "--system")))
      (return (system-factories))))
  (let
    [now (sockets.now-ms 0)]
    [deadline (+ now 30000)]
    (when (< now 0) (return 30))
    (cfg (not windows) (unless (unsupported-factory? deadline) (return 33)))
    (match (unsafe
      (thread.spawn worker deadline))
      [(ThreadSpawnErr _) 31]
      [(ThreadSpawnOk handle)
        (let
          [port (await-port deadline)]
          [result
            (if (> port 0)
              (client port deadline)
              (cond
                [(>= port -99) (+ 60 (- 0 port))]
                [(= port -100) 32]
                [else 34]))]
          (atomic.atomic-i64-store! (& control) 1 1)
          (let
            [peer
              (thread.join-result-value-or
                (unsafe
                  (thread.join handle))
                -1)]
            (if (= result 42)
              peer
              result)))])))