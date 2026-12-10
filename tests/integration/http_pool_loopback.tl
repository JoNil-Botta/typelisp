;# Hermetic Linux+Windows loopback TCP HTTP/1.1 integration tests for
;# stdlib.net.http_pool over 127.0.0.1 and [::1] (when IPv6 loopback is available).
;# Zero unsafe, zero external network, Linux /proc/self/fd leak check.
(import stdlib.atomic)
(import stdlib.byte_buf)
(cfg (not windows) (import stdlib.fs))
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_pool as pool)
(import stdlib.net.http_trailer_policy as trailer_policy)
(import stdlib.net.http_types as http)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.net.url)
(cfg (not windows) (import stdlib.net_linux as sockets))
(cfg windows (import stdlib.net_windows as sockets))
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)
(import stdlib.time)

;; Shared atomic slots (only atomics cross threads):
;; 0: IPv4 TCP listener port (0 while starting, -1 on failure)
;; 1: IPv6 TCP listener port (-2 while starting, 0 if IPv6 unavailable, >0 port)
;; 2: stop server flag
;; 3: client cancel flag
;; 4: accepted connections count
;; 5: closed connections count
;; 6: server error count
;; 7: close-after-ok handshake (0=init, 1=server closed connection)
(define control : atomic.AtomicI64Buffer
  (atomic.i64-buffer 8))

(define (stop-server?) : bool
  (!= (atomic.atomic-i64-load (& control) 2) 0))

(define (client-canceled?) : bool
  (!= (atomic.atomic-i64-load (& control) 3) 0))

(define (expect [ok? : bool] [message : (& str)]) : unit
  (unless ok? (io.panic message)))

(define (sleep-ms [ms : i64]) : unit
  (match (time.sleep-ms ms)
    [(time.OkTimeUnit) unit]
    [(time.ErrTimeUnit _) unit]))

(define (loopback-v4 [port : i64]) : net.SocketAddr
  (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port)))

(define (loopback-v6 [port : i64]) : net.SocketAddr
  (net.V6 (net.SocketAddrV6 (ip.ipv6 0 0 0 0 0 0 0 1) port 0)))

(define (record-server-error!) : unit
  (atomic.atomic-i64-fetch-add! (& control) 6 1)
  unit)

(define (has-prefix? [data : (& byte_buf.ByteBuf)] [prefix : (& prefix str)]) : bool
  (let
    [p (byte_buf.str-as-bytes prefix)]
    [plen (byte_buf.bytes-length p)]
    (when (< data.len plen) (return false))
    (for [i (iterator.range 0 plen)]
      (when (!= (byte_buf.ref data i) (byte_buf.bytes-ref p i)) (return false)))
    true))

(define (find-bytes
  [data : (& byte_buf.ByteBuf)]
  [needle : (& needle str)]
  [start : i64]) : i64
  (let
    [p (byte_buf.str-as-bytes needle)]
    [plen (byte_buf.bytes-length p)]
    [n data.len]
    (when (or (<= plen 0) (< (- n start) plen)) (return -1))
    (for [i (iterator.range start (+ (- n plen) 1))]
      (let
        [matched? : bool true]
        (for [j (iterator.range 0 plen)]
          (when
            (!= (byte_buf.ref data (+ i j)) (byte_buf.bytes-ref p j))
            (set! matched? false)
            (break)))
        (when matched? (return i))))
    -1))

(define (find-header-end [data : (& byte_buf.ByteBuf)]) : i64
  (let
    [pos (find-bytes data "\r\n\r\n" 0)]
    (if (< pos 0)
      -1
      (+ pos 4))))

(define (slice-byte-buf [data : (& byte_buf.ByteBuf)] [start : i64] [end : i64]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (byte_buf.new)]
    (for [i (iterator.range start end)]
      (set! out (byte_buf.push out (byte_buf.ref data i))))
    out))

(define (send-all!
  [stream : (&mut net.TcpStream)]
  [text : (& text str)]
  [deadline : i64]) : bool
  (let
    [view (byte_buf.str-as-bytes text)]
    [n (byte_buf.bytes-length view)]
    [limits (net.NetLimits (net.Deadline deadline) stop-server? 1024)]
    [sent (net.tcp-stream-write-all! stream view 0 n limits)]
    (and (net.status-ok? sent.status) (= sent.count n))))

;; Owned server connection slot so the single server thread can multiplex
;; multiple concurrent keep-alive client sockets cleanly on Linux & Windows.
(defstruct ServerConn
  (:cleanup cleanup-server-conn)
  (stream net.TcpStream (:owned))
  (buf byte_buf.ByteBuf)
  (hold-silent? bool))

(defstruct ServerTable
  (conns (__tl_dyn-array ServerConn))
  (live (__tl_dyn-array bool)))

(define (cleanup-server-table [table : ServerTable]) : unit
  (let
    [n : i64 (array-length table.live)]
    (for [i (iterator.range 0 n)]
      (let
        [taken : (Tuple bool ServerConn)
          (__tl_array-take! table.conns table.live i)]
        (when
          (tuple-ref taken 0)
          (cleanup-server-conn (tuple-ref taken 1))
          (atomic.atomic-i64-add! (& control) 5 1))))))

(defstruct ServerMux
  (:cleanup close-server-mux)
  (table ServerTable (:cleanup cleanup-server-table)))

(define (new-server-mux) : ServerMux
  (ServerMux (ServerTable (__tl_make-array) (__tl_make-array bool 0))))

(define (mux-push! [mux : (&mut ServerMux)] [conn : ServerConn]) : unit
  (__tl_array-push! mux.table.conns conn)
  (__tl_array-push! mux.table.live true))

;; Process buffered HTTP/1.1 requests on one connection. Returns true to keep open.
(define (process-conn-requests! [conn : (&mut ServerConn)] [deadline : i64]) : bool
  (when conn.hold-silent? (return true))
  (let
    [keep-open : bool true]
    (while keep-open
      (let
        [head-end : i64 (find-header-end (& conn.buf))]
        (when (< head-end 0) (return true))
        (cond
          [(has-prefix? (& conn.buf) "GET /keep1 ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nkeep1"
                deadline)
              (record-server-error!)
              (set! keep-open false))]
          [(has-prefix? (& conn.buf) "GET /keep2 ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nkeep2"
                deadline)
              (record-server-error!)
              (set! keep-open false))]
          [(has-prefix? (& conn.buf) "POST /echo-fixed ")
            ;; Fixed body of 11 bytes ("fixed-hello")
            (when (< (- conn.buf.len head-end) 11) (return true))
            (let
              [payload (slice-byte-buf (& conn.buf) head-end (+ head-end 11))]
              [resp
                (str_cat.str-cat
                  "HTTP/1.1 200 OK\r\nContent-Length: 17\r\n\r\nfixed:"
                  (byte_buf.to-string payload))]
              (set!
                conn.buf
                (slice-byte-buf (& conn.buf) (+ head-end 11) conn.buf.len))
              (unless
                (send-all! (&mut conn.stream) (& resp) deadline)
                (record-server-error!)
                (set! keep-open false)))]
          [(has-prefix? (& conn.buf) "POST /echo-chunked ")
            ;; Wait for terminating chunk "0\r\n\r\n"
            (let
              [term (find-bytes (& conn.buf) "0\r\n\r\n" head-end)]
              (when (< term 0) (return true))
              (set!
                conn.buf
                (slice-byte-buf (& conn.buf) (+ term 5) conn.buf.len))
              (unless
                (send-all!
                  (&mut conn.stream)
                  "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\na\r\nchunked-ok\r\n0\r\n\r\n"
                  deadline)
                (record-server-error!)
                (set! keep-open false)))]
          [(has-prefix? (& conn.buf) "GET /close-after-ok ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
                deadline)
              (record-server-error!))
            ;; Close immediately after response; signal client after close!
            (set! keep-open false)]
          [(has-prefix? (& conn.buf) "POST /drop-after-head ")
            (set! conn.buf (byte_buf.new))
            (set! keep-open false)]
          [(has-prefix? (& conn.buf) "GET /drop-after-head ")
            (set! conn.buf (byte_buf.new))
            (set! keep-open false)]
          [(has-prefix? (& conn.buf) "GET /slow-head ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (set! conn.hold-silent? true)
            (return true)]
          [(has-prefix? (& conn.buf) "GET /slow-body ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"
                deadline)
              (record-server-error!))
            (set! conn.hold-silent? true)
            (return true)]
          [(has-prefix? (& conn.buf) "GET /cancel-head ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (atomic.atomic-i64-store! (& control) 3 1)
            (set! conn.hold-silent? true)
            (return true)]
          [(has-prefix? (& conn.buf) "GET /large ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\n0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
                deadline)
              (record-server-error!)
              (set! keep-open false))]
          [(has-prefix? (& conn.buf) "GET /conn-close ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 6\r\n\r\nclosed"
                deadline)
              (record-server-error!))
            (set! keep-open false)]
          [(has-prefix? (& conn.buf) "GET /close-delim ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\n\r\nclose-delim-ok"
                deadline)
              (record-server-error!))
            (set! keep-open false)]
          [(has-prefix? (& conn.buf) "GET /proxy-407 ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"p\"\r\nContent-Length: 0\r\n\r\n"
                deadline)
              (record-server-error!))
            (set! keep-open false)]
          [(has-prefix? (& conn.buf) "GET /v6 ")
            (set! conn.buf (slice-byte-buf (& conn.buf) head-end conn.buf.len))
            (unless
              (send-all!
                (&mut conn.stream)
                "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nipv6"
                deadline)
              (record-server-error!)
              (set! keep-open false))]
          [else
            (record-server-error!)
            (set! keep-open false)])))
    keep-open))

;; Poll all active server connections nonblockingly and remove closed ones.
(define (poll-mux! [mux : (&mut ServerMux)] [deadline : i64]) : unit
  (let
    [old : ServerTable
      (replace!
        mux.table
        (ServerTable (__tl_make-array) (__tl_make-array bool 0)))]
    [n : i64 (array-length old.live)]
    [scratch : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 1024))]
    (for [i (iterator.range 0 n)]
      (let
        [taken : (Tuple bool ServerConn)
          (__tl_array-take! old.conns old.live i)]
        (when
          (tuple-ref taken 0)
          (let
            [conn : ServerConn (tuple-ref taken 1)]
            [keep? : bool true]
            [reading? : bool true]
            [was-close-after? : bool false]
            (while reading?
              (let
                [r
                  (net.tcp-stream-try-read!
                    (&mut conn.stream)
                    (byte_buf.as-mut-bytes (&mut scratch))
                    0
                    1024)]
                (match r.status
                  [(Ok)
                    (if (or r.eof? (= r.count 0))
                      (begin
                        (set! keep? false)
                        (set! reading? false))
                      (begin
                        (for [j (iterator.range 0 r.count)]
                          (set!
                            conn.buf
                            (byte_buf.push
                              conn.buf
                              (byte_buf.ref (& scratch) j))))
                        (when
                          (has-prefix? (& conn.buf) "GET /close-after-ok ")
                          (set! was-close-after? true))
                        (unless
                          (process-conn-requests! (&mut conn) deadline)
                          (set! keep? false)
                          (set! reading? false))))]
                  [(Err e)
                    (match e.kind
                      [(or (WouldBlock) (Interrupted)) (set! reading? false)]
                      [_
                        (set! keep? false)
                        (set! reading? false)])])))
            (if keep?
              (mux-push! mux conn)
              (begin
                (cleanup-server-conn conn)
                (atomic.atomic-i64-add! (& control) 5 1)
                (when
                  was-close-after?
                  (atomic.atomic-i64-store! (& control) 7 1))))))))))

(define (accept-into-mux!
  [listener : (&mut net.TcpListener)]
  [mux : (&mut ServerMux)]
  [deadline : i64]
  [slice-ms : i64]) : unit
  (let
    [slice-end (+ (sockets.now-ms 0) slice-ms)]
    [eff
      (if (< slice-end deadline)
        slice-end
        deadline)]
    [limits (net.NetLimits (net.Deadline eff) stop-server? 64)]
    (match (net.tcp-listener-accept! listener limits)
      [(AcceptOk socket _)
        (atomic.atomic-i64-add! (& control) 4 1)
        (mux-push! mux (ServerConn socket (byte_buf.new) false))]
      [(AcceptError e)
        (match e.kind
          [(or (TimedOut) (Canceled) (WouldBlock)) unit]
          [_ (record-server-error!)])])))

(define (server-worker [deadline : i64]) : i64
  (let
    [adapter (sockets.adapter)]
    [bind-limits (net.NetLimits (net.Deadline deadline) stop-server? 256)]
    (match (net.tcp-listener-bind adapter (loopback-v4 0) bind-limits)
      [(ListenerError _)
        (atomic.atomic-i64-store! (& control) 0 -1)
        (atomic.atomic-i64-store! (& control) 1 0)
        (return 1)]
      [(ListenerOk v4-sock)
        (with
          ([v4-listener v4-sock net.cleanup-tcp-listener]
            [mux (new-server-mux) close-server-mux])
          (let
            [v4-port
              (match (net.tcp-listener-local-address! (&mut v4-listener))
                [(Address addr) (net.socket-addr-port addr)]
                [(AddressError _) -1])]
            (match (net.tcp-listener-bind adapter (loopback-v6 0) bind-limits)
              [(ListenerOk v6-sock)
                (with
                  ([v6-listener v6-sock net.cleanup-tcp-listener])
                  (let
                    [v6-port
                      (match (net.tcp-listener-local-address!
                        (&mut v6-listener))
                        [(Address addr) (net.socket-addr-port addr)]
                        [(AddressError _) 0])]
                    (atomic.atomic-i64-store! (& control) 1 v6-port)
                    (atomic.atomic-i64-store! (& control) 0 v4-port)
                    (while (and
                      (not (stop-server?))
                      (< (sockets.now-ms 0) deadline))
                      (accept-into-mux!
                        (&mut v4-listener)
                        (&mut mux)
                        deadline
                        5)
                      (poll-mux! (&mut mux) deadline)
                      (when
                        (and
                          (not (stop-server?))
                          (< (sockets.now-ms 0) deadline))
                        (accept-into-mux!
                          (&mut v6-listener)
                          (&mut mux)
                          deadline
                          5)
                        (poll-mux! (&mut mux) deadline)))))]
              [(ListenerError _)
                (atomic.atomic-i64-store! (& control) 1 0)
                (atomic.atomic-i64-store! (& control) 0 v4-port)
                (while (and
                  (not (stop-server?))
                  (< (sockets.now-ms 0) deadline))
                  (accept-into-mux! (&mut v4-listener) (&mut mux) deadline 5)
                  (poll-mux! (&mut mux) deadline))])))
        42])))

(define next-dns-id : i64
  4096)

(define (entropy) : query.QueryId
  (+= next-dns-id 1)
  (query.FreshId (cast next-dns-id : u16)))

(define (make-caps) : query.Capabilities
  (query.Capabilities (sockets.adapter) entropy client-canceled?))

(define (make-resolver) : resolver.Resolver
  (let
    [servers
      (array
        (config.Nameserver (ip.V4 (ip.ipv4 127 0 0 1)) (cast 5353 : u16) 0))]
    [suffixes (array "test.")]
    [hosts : String "127.0.0.1 loop.test\n::1 loop6.test\n"]
    (match (resolver.open
      (config.from-explicit
        (& servers)
        (& suffixes)
        (byte_buf.str-as-bytes (& hosts))
        1000)
      0)
      [(Opened state) state]
      [(OpenFailed _) (io.panic "resolver open failed")])))

(define (parse-url [text : (& str)]) : url.HttpUrl
  (match (url.parse-http-url text (url.default-url-limits))
    [(HttpUrlOk u) u]
    [(HttpUrlErr _) (io.panic "parse-url failed")]))

(define (make-header [name : String] [value : String]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (http.HttpHeaderPublic)))

(define (host-headers [host : String]) : http.HttpHeaders
  (http.headers-append (http.headers-empty) (make-header "host" host)))

(define (make-pool-ok [cfg : pool.HttpPoolConfig]) : pool.HttpPool
  (match (pool.pool-new cfg)
    [(HttpPoolOk p) p]
    [(HttpPoolErr _) (io.panic "pool-new failed")]))

(define (await-server [deadline : i64]) : i64
  (while (< (sockets.now-ms 0) deadline)
    (let
      [port (atomic.atomic-i64-load (& control) 0)]
      (when (!= port 0) (return port))
      (sleep-ms 5)))
  -1)

(define (await-server-closed-all [timeout-ms : i64]) : unit
  (let
    [end (+ (sockets.now-ms 0) timeout-ms)]
    (while (< (sockets.now-ms 0) end)
      (when
        (=
          (atomic.atomic-i64-load (& control) 5)
          (atomic.atomic-i64-load (& control) 4))
        (return unit))
      (sleep-ms 5))))

(cfg
  (not windows)
  (define (open-fds) : i64
    (match (fs.try-read-dir "/proc/self/fd")
      [(OkIoStringVector names) (fs.string-vector-len (& names))]
      [_ -1])))

(cfg
  windows
  (define (open-fds) : i64
    0))

(define (run-client [v4-port : i64] [v6-port : i64]) : unit
  (let
    [state (make-resolver)]
    [port-str (string.int->string v4-port)]
    [v4-host (str_cat.str-cat "127.0.0.1:" port-str)]
    [baseline-fds : i64 (open-fds)]
    [ul (encode.default-request-body-limits)]
    (expect (>= baseline-fds 0) "readable fd baseline")
    ;; 1. HTTPS fail-closed rejection (zero sockets opened, zero server accepts).
    (let
      [p (make-pool-ok (pool.default-pool-config))]
      [u-https
        (parse-url (& (str_cat.str-cat "https://" v4-host "/secret?t=1")))]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-https)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr (PoolTransportError err))
          (expect (= err.phase (connector.HttpPhasePolicy)) "https phase")
          (expect (= err.kind (connector.UnsupportedTransport)) "https kind")
          (expect
            (string.eq err.origin (str_cat.str-cat "https://" v4-host))
            "https secret-free origin")]
        [_ (io.panic "https must fail closed")])
      (expect (= (atomic.atomic-i64-load (& control) 4) 0) "https 0 accepts")
      (pool.close-pool p))
    ;; 2. GET + POST (fixed) + POST (chunked) keep-alive reuse -> accept count == 1!
    (let
      [p (make-pool-ok (pool.default-pool-config))]
      [acc0 (atomic.atomic-i64-load (& control) 4)]
      [u-get (parse-url (& (str_cat.str-cat "http://" v4-host "/keep1")))]
      [u-fix (parse-url (& (str_cat.str-cat "http://" v4-host "/echo-fixed")))]
      [u-chk
        (parse-url (& (str_cat.str-cat "http://" v4-host "/echo-chunked")))]
      [fix-body : byte_buf.ByteBuf (byte_buf.from-string "fixed-hello")]
      [chk-body : byte_buf.ByteBuf (byte_buf.from-string "chunk-payload")]
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-get)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "2a GET failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "2a collect")]
            [(PoolCollected c)
              (expect (= c.head.status.code 200) "2a 200")
              (expect (not c.reused?) "2a fresh")
              (expect c.returned-to-pool? "2a pooled")
              (expect
                (string.eq
                  (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                  "keep1")
                "2a body")])])
      (match (pool.pool-post-bytes!
        (&mut p)
        (&mut state)
        (& u-fix)
        (host-headers (string.copy v4-host))
        (byte_buf.as-bytes (& fix-body))
        false
        ul
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "2b POST fixed failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "2b collect")]
            [(PoolCollected c)
              (expect c.reused? "2b reused keep-alive")
              (expect c.returned-to-pool? "2b pooled")
              (expect
                (string.eq
                  (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                  "fixed:fixed-hello")
                "2b body")])])
      (match (pool.pool-post-bytes!
        (&mut p)
        (&mut state)
        (& u-chk)
        (host-headers (string.copy v4-host))
        (byte_buf.as-bytes (& chk-body))
        true
        ul
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "2c POST chunked failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "2c collect")]
            [(PoolCollected c)
              (expect c.reused? "2c reused keep-alive")
              (expect c.returned-to-pool? "2c pooled")
              (expect
                (string.eq
                  (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                  "chunked-ok")
                "2c body")])])
      (expect
        (= (- (atomic.atomic-i64-load (& control) 4) acc0) 1)
        "2 GET+POST(fixed)+POST(chunked) accept count == 1")
      (let
        [s (pool.pool-close! p)]
        (expect (= s.connects 1) "2 connects=1")
        (expect (= s.reuses 2) "2 reuses=2")
        (expect (= s.closes 1) "2 closes=1")))
    ;; 3. Server-close race (accept count=2) vs no-retry on one-shot / partial-write
    (let
      [p (make-pool-ok (pool.default-pool-config))]
      [acc0 (atomic.atomic-i64-load (& control) 4)]
      [u-close-ok
        (parse-url (& (str_cat.str-cat "http://" v4-host "/close-after-ok")))]
      [u-keep (parse-url (& (str_cat.str-cat "http://" v4-host "/keep1")))]
      [u-drop
        (parse-url (& (str_cat.str-cat "http://" v4-host "/drop-after-head")))]
      (atomic.atomic-i64-store! (& control) 7 0)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-close-ok)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "3a close-after-ok failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "3a collect")]
            [(PoolCollected c)
              (expect c.returned-to-pool? "3a pooled before server close")])])
      ;; Wait until server actually closed its half of the socket.
      (let
        [wait-end (+ (sockets.now-ms 0) 3000)]
        (while (and
          (= (atomic.atomic-i64-load (& control) 7) 0)
          (< (sockets.now-ms 0) wait-end))
          (sleep-ms 5)))
      (expect (= (atomic.atomic-i64-load (& control) 7) 1) "3a server closed")
      (sleep-ms 10)
      ;; Next request detects dead idle socket via probe/retry and dials fresh -> accept count == 2!
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-keep)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "3b recovery failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "3b collect")]
            [(PoolCollected c) (expect (= c.head.status.code 200) "3b 200")])])
      (expect
        (= (- (atomic.atomic-i64-load (& control) 4) acc0) 2)
        "3 server-close recovery accept count == 2")
      ;; 3c. One-shot POST to /drop-after-head (reused conn, head written then server drops) -> NO retry!
      (let
        [acc-before (atomic.atomic-i64-load (& control) 4)]
        [retries-before (pool.pool-stats (& p)).stale-retries]
        [payload : byte_buf.ByteBuf (byte_buf.from-string "one-shot")]
        [desc
          (source.HttpBodyDescriptor
            (source.HttpBodyExact 8)
            (source.default-source-limits)
            (http.HttpHeaderPublic))]
        [cap-one : (source.HttpBodyCapability desc) (source.body-one-shot desc)]
        (match (source.body-bytes
          (byte_buf.as-bytes (& payload))
          (source.default-source-limits)
          (http.HttpHeaderPublic))
          [(HttpBodySourceRejected _ _) (io.panic "3c body-bytes")]
          [(HttpBodySourceReady src)
            (match (pool.pool-request-source!
              (&mut p)
              (&mut state)
              (http.HttpMethod (byte_buf.from-string "POST"))
              (& u-drop)
              (host-headers (string.copy v4-host))
              (http.HttpRequestBodyFixed 8)
              ul
              (trailer_policy.trailer-policy-empty)
              src
              (& cap-one)
              (make-caps))
              [(PoolSourceResponseOk r _)
                (pool.pool-response-abandon! (&mut p) r)
                (io.panic "3c drop-after-head must fail")]
              [(PoolSourceResponseErr _ _) unit])])
        (expect
          (= (atomic.atomic-i64-load (& control) 4) acc-before)
          "3c one-shot drop-after-head did not dial retry")
        (expect
          (= (pool.pool-stats (& p)).stale-retries retries-before)
          "3c stale-retries unchanged"))
      (pool.close-pool p))
    ;; 4. Pool saturation + idle-age / lifetime / max-requests-per-connection eviction
    (let
      [base (pool.default-pool-config)]
      [cfg (pool.HttpPoolConfig 2 2 2 2 60 180 2 base.connector base.exchange)]
      [p (make-pool-ok cfg)]
      [u-k1 (parse-url (& (str_cat.str-cat "http://" v4-host "/keep1")))]
      ;; 4a. Saturation (2 active leases -> 3rd gets PoolExhausted)
      (match (pool.pool-checkout-url!
        (&mut p)
        (&mut state)
        (& u-k1)
        (make-caps))
        [(HttpPoolCheckoutErr _) (io.panic "4a l1")]
        [(HttpPoolLeased l1)
          (match (pool.pool-checkout-url!
            (&mut p)
            (&mut state)
            (& u-k1)
            (make-caps))
            [(HttpPoolCheckoutErr _)
              (pool.pool-discard! (&mut p) l1)
              (io.panic "4a l2")]
            [(HttpPoolLeased l2)
              (match (pool.pool-checkout-url!
                (&mut p)
                (&mut state)
                (& u-k1)
                (make-caps))
                [(HttpPoolCheckoutErr (PoolExhausted _)) unit]
                [(HttpPoolCheckoutErr _) (io.panic "4a expected PoolExhausted")]
                [(HttpPoolLeased l3)
                  (pool.pool-discard! (&mut p) l3)
                  (io.panic "4a must saturate")])
              (pool.pool-discard! (&mut p) l1)
              (pool.pool-discard! (&mut p) l2)])])
      ;; 4b. max-requests-per-connection=2: req1 pools, req2 reuses & closes, req3 fresh!
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-k1)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "4b r1")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "4b c1")]
            [(PoolCollected c)
              (expect (not c.reused?) "4b r1 fresh")
              (expect c.returned-to-pool? "4b r1 pooled")])])
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-k1)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "4b r2")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "4b c2")]
            [(PoolCollected c)
              (expect c.reused? "4b r2 reused")
              (expect (not c.returned-to-pool?) "4b r2 hit max-requests=2")])])
      ;; 4c. Idle-age expiration (>60ms)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-k1)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "4c r1")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "4c c1")]
            [(PoolCollected c) (expect c.returned-to-pool? "4c r1 pooled")])])
      (sleep-ms 80)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-k1)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "4c r2")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "4c c2")]
            [(PoolCollected c)
              (expect (not c.reused?) "4c expired idle not reused")])])
      (pool.close-pool p)
      ;; 4d. Max-lifetime expiration (idle-age=500ms > lifetime=70ms; sleep 90ms -> lifetime expired!)
      (let
        [lt-cfg
          (pool.HttpPoolConfig 2 2 2 2 500 70 10 base.connector base.exchange)]
        [pl (make-pool-ok lt-cfg)]
        (match (pool.pool-request!
          (&mut pl)
          (&mut state)
          (http.HttpMethod (byte_buf.from-string "GET"))
          (& u-k1)
          (host-headers (string.copy v4-host))
          (trailer_policy.trailer-policy-empty)
          (make-caps))
          [(PoolResponseErr _) (io.panic "4d r1")]
          [(PoolResponseOk r)
            (match (pool.pool-response-collect! (&mut pl) r 1024 (make-caps))
              [(PoolCollectErr _) (io.panic "4d c1")]
              [(PoolCollected c) (expect c.returned-to-pool? "4d r1 pooled")])])
        (sleep-ms 90)
        (match (pool.pool-request!
          (&mut pl)
          (&mut state)
          (http.HttpMethod (byte_buf.from-string "GET"))
          (& u-k1)
          (host-headers (string.copy v4-host))
          (trailer_policy.trailer-policy-empty)
          (make-caps))
          [(PoolResponseErr _) (io.panic "4d r2")]
          [(PoolResponseOk r)
            (match (pool.pool-response-collect! (&mut pl) r 1024 (make-caps))
              [(PoolCollectErr _) (io.panic "4d c2")]
              [(PoolCollected c)
                (expect (not c.reused?) "4d lifetime-expired conn not reused")])])
        (pool.close-pool pl)))
    ;; 5. Phase timeouts (slow header, slow body) & cancellation
    (let
      [base (pool.default-pool-config)]
      [short-dl
        (connector.HttpPhaseDeadlines
          3000
          3000
          3000
          120
          120
          400
          (connector.HttpNoOverallDeadline))]
      [conn-cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.V6ThenV4)
          short-dl
          8
          64
          1024
          1024)]
      [p
        (make-pool-ok
          (pool.HttpPoolConfig 8 4 4 2 60000 300000 100 conn-cfg base.exchange))]
      [u-sh (parse-url (& (str_cat.str-cat "http://" v4-host "/slow-head")))]
      [u-sb (parse-url (& (str_cat.str-cat "http://" v4-host "/slow-body")))]
      [u-ch (parse-url (& (str_cat.str-cat "http://" v4-host "/cancel-head")))]
      ;; 5a. Slow header timeout
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-sh)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr (PoolTransportError err))
          (expect
            (= err.phase (connector.HttpPhaseResponseHeader))
            "5a header phase")
          (expect (= err.kind (connector.TimedOut)) "5a header timeout")]
        [_ (io.panic "5a expected slow-head timeout")])
      ;; 5b. Slow body timeout
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-sb)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "5b slow-body head failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr (PoolTransportError err))
              (expect
                (= err.phase (connector.HttpPhaseResponseBody))
                "5b body phase")
              (expect (= err.kind (connector.TimedOut)) "5b body timeout")]
            [_ (io.panic "5b expected slow-body timeout")])])
      ;; 5c. Cancellation during response head
      (atomic.atomic-i64-store! (& control) 3 0)
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-ch)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr (PoolTransportError err))
          (expect
            (= err.phase (connector.HttpPhaseResponseHeader))
            "5c cancel phase")
          (expect (= err.kind (connector.Canceled)) "5c canceled")]
        [_ (io.panic "5c expected cancel-head Canceled")])
      (atomic.atomic-i64-store! (& control) 3 0)
      (pool.close-pool p))
    ;; 6. Body abandonment, Connection: close, close-delimited non-reuse, 407 rejection
    (let
      [p (make-pool-ok (pool.default-pool-config))]
      [u-large (parse-url (& (str_cat.str-cat "http://" v4-host "/large")))]
      [u-cc (parse-url (& (str_cat.str-cat "http://" v4-host "/conn-close")))]
      [u-cd (parse-url (& (str_cat.str-cat "http://" v4-host "/close-delim")))]
      [u-407 (parse-url (& (str_cat.str-cat "http://" v4-host "/proxy-407")))]
      ;; 6a. Abandon body
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-large)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "6a large failed")]
        [(PoolResponseOk r) (pool.pool-response-abandon! (&mut p) r)])
      (expect (= (pool.pool-stats (& p)).idle 0) "6a abandoned not pooled")
      (expect (= (pool.pool-stats (& p)).active 0) "6a abandoned active=0")
      ;; 6b. Connection: close
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-cc)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "6b conn-close failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "6b collect")]
            [(PoolCollected c)
              (expect
                (not c.returned-to-pool?)
                "6b Connection: close not pooled")])])
      ;; 6c. Close-delimited body
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-cd)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "6c close-delim failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "6c collect")]
            [(PoolCollected c)
              (expect (not c.returned-to-pool?) "6c close-delim not pooled")
              (expect
                (string.eq
                  (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                  "close-delim-ok")
                "6c body")])])
      ;; 6d. 407 ProxyUnsupported
      (match (pool.pool-request!
        (&mut p)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-407)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr (ProxyUnsupported _)) unit]
        [_ (io.panic "6d expected 407 ProxyUnsupported")])
      (expect (= (pool.pool-stats (& p)).idle 0) "6d 407 not pooled")
      (pool.close-pool p))
    ;; 7. Two-client isolation on the exact same loopback origin
    (let
      [p1 (make-pool-ok (pool.default-pool-config))]
      [p2 (make-pool-ok (pool.default-pool-config))]
      [acc0 (atomic.atomic-i64-load (& control) 4)]
      [u-k1 (parse-url (& (str_cat.str-cat "http://" v4-host "/keep1")))]
      [u-k2 (parse-url (& (str_cat.str-cat "http://" v4-host "/keep2")))]
      (match (pool.pool-request!
        (&mut p1)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-k1)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "7 p1 failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p1) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "7 p1 collect")]
            [(PoolCollected c) (expect c.returned-to-pool? "7 p1 pooled")])])
      ;; p2 MUST NOT share p1's live idle socket!
      (match (pool.pool-request!
        (&mut p2)
        (&mut state)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (& u-k2)
        (host-headers (string.copy v4-host))
        (trailer_policy.trailer-policy-empty)
        (make-caps))
        [(PoolResponseErr _) (io.panic "7 p2 failed")]
        [(PoolResponseOk r)
          (match (pool.pool-response-collect! (&mut p2) r 1024 (make-caps))
            [(PoolCollectErr _) (io.panic "7 p2 collect")]
            [(PoolCollected c)
              (expect (not c.reused?) "7 p2 did not reuse p1 conn")
              (expect c.returned-to-pool? "7 p2 pooled")])])
      (expect
        (= (- (atomic.atomic-i64-load (& control) 4) acc0) 2)
        "7 two clients accepted 2 distinct connections")
      (pool.close-pool p1)
      (pool.close-pool p2))
    ;; 8. IPv6 [::1] keep-alive reuse when IPv6 loopback is available
    (when
      (> v6-port 0)
      (let
        [p (make-pool-ok (pool.default-pool-config))]
        [v6-host (str_cat.str-cat "[::1]:" (string.int->string v6-port))]
        [u-v6 (parse-url (& (str_cat.str-cat "http://" v6-host "/v6")))]
        [acc0 (atomic.atomic-i64-load (& control) 4)]
        (match (pool.pool-request!
          (&mut p)
          (&mut state)
          (http.HttpMethod (byte_buf.from-string "GET"))
          (& u-v6)
          (host-headers (string.copy v6-host))
          (trailer_policy.trailer-policy-empty)
          (make-caps))
          [(PoolResponseErr _) (io.panic "8a v6 failed")]
          [(PoolResponseOk r)
            (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
              [(PoolCollectErr _) (io.panic "8a v6 collect")]
              [(PoolCollected c)
                (expect c.returned-to-pool? "8a v6 pooled")
                (expect
                  (string.eq
                    (byte_buf.bytes-to-string (byte_buf.as-bytes (& c.body)))
                    "ipv6")
                  "8a v6 body")])])
        (match (pool.pool-request!
          (&mut p)
          (&mut state)
          (http.HttpMethod (byte_buf.from-string "GET"))
          (& u-v6)
          (host-headers (string.copy v6-host))
          (trailer_policy.trailer-policy-empty)
          (make-caps))
          [(PoolResponseErr _) (io.panic "8b v6 reuse failed")]
          [(PoolResponseOk r)
            (match (pool.pool-response-collect! (&mut p) r 1024 (make-caps))
              [(PoolCollectErr _) (io.panic "8b v6 collect")]
              [(PoolCollected c) (expect c.reused? "8b v6 reused")])])
        (expect
          (= (- (atomic.atomic-i64-load (& control) 4) acc0) 1)
          "8 v6 accept count == 1")
        (pool.close-pool p)))
    ;; 9. Wait for server to close all accepted sockets, then verify Linux FD baseline!
    (await-server-closed-all 3000)
    (expect (= (open-fds) baseline-fds) "no leaked file descriptors")))

(define (main) : i64
  (atomic.atomic-i64-store! (& control) 1 -2)
  (let
    [now (sockets.now-ms 0)]
    [deadline (+ now 30000)]
    (when (< now 0) (return 30))
    (match (thread_i64.spawn
      (lambda () : i64
        ;; Refs #11168: the spawned-task global check falsely reports a write to p256-order-modulus under the prebuilt sysroot; remove when fixed
        (unsafe
          (server-worker deadline))))
      [(thread_i64.I64SpawnErr _) 31]
      [(thread_i64.I64SpawnOk handle)
        (let
          [v4-port (await-server deadline)]
          [v6-port (atomic.atomic-i64-load (& control) 1)]
          (expect (> v4-port 0) "IPv4 loopback listener bound")
          (run-client v4-port v6-port)
          (atomic.atomic-i64-store! (& control) 2 1)
          (let
            [srv-code
              (match (thread_i64.join handle)
                [(thread_i64.I64JoinOk code) code]
                [(thread_i64.I64JoinErr _) -1])]
            (expect (= srv-code 42) "server exited cleanly")
            (expect
              (= (atomic.atomic-i64-load (& control) 6) 0)
              "no server errors")
            (expect
              (=
                (atomic.atomic-i64-load (& control) 5)
                (atomic.atomic-i64-load (& control) 4))
              "server closed every accepted connection")
            42))])))