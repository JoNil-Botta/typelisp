;# Hermetic Linux+Windows loopback TCP HTTP/1.1 integration tests for
;# stdlib.net.http_connector and stdlib.net.http_exchange's TCP stream seam.
(import stdlib.atomic)
(import stdlib.byte_buf)
(cfg (not windows) (import stdlib.fs))
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_body_decode as body)
(import stdlib.net.http_body_encode as encode)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_exchange as exchange)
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
(import stdlib.time)

;; Shared atomic slots (only atomics cross threads):
;; 0: IPv4 TCP listener port (0 while starting, -1 on failure)
;; 1: IPv6 TCP listener port (-2 while starting, 0 if IPv6 unavailable, >0 port)
;; 2: stop server flag
;; 3: client cancel flag
;; 4: accepted connections count
;; 5: closed connections count
;; 6: server error count
;; 7: local silent UDP DNS port (0 while starting, -1 on failure)
;; 8: unsolicited-byte handshake (0=init, 1=client ready, 2=server sent byte)
;; 9: close-after handshake (0=init, 1=server closed connection)
(define control : atomic.AtomicI64Buffer
  (atomic.i64-buffer 10))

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

(define (find-header-end [data : (& byte_buf.ByteBuf)]) : i64
  (let
    [n data.len]
    (when (< n 4) (return -1))
    (for [i (iterator.range 0 (- n 3))]
      (when
        (and
          (= (byte_buf.ref data i) 13)
          (= (byte_buf.ref data (+ i 1)) 10)
          (= (byte_buf.ref data (+ i 2)) 13)
          (= (byte_buf.ref data (+ i 3)) 10))
        (return (+ i 4))))
    -1))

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

(define (read-until-header-end!
  [stream : (&mut net.TcpStream)]
  [deadline : i64]) : byte_buf.ByteBuf
  (let
    [acc : byte_buf.ByteBuf (byte_buf.new)]
    [chunk : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 512))]
    [limits (net.NetLimits (net.Deadline deadline) stop-server? 1024)]
    (while (and (< (find-header-end (& acc)) 0) (< acc.len 4096))
      (let
        [r
          (net.tcp-stream-read!
            stream
            (byte_buf.as-mut-bytes (&mut chunk))
            0
            512
            limits)]
        (match r.status
          [(Err _) (return (byte_buf.new))]
          [(Ok)
            (when (or r.eof? (= r.count 0)) (return (byte_buf.new)))
            (for [i (iterator.range 0 r.count)]
              (set! acc (byte_buf.push acc (byte_buf.ref (& chunk) i))))])))
    acc))

(define (drain-until-close! [stream : (&mut net.TcpStream)] [deadline : i64]) : unit
  (let
    [chunk : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 64))]
    [done : bool false]
    (while (and (not done) (not (stop-server?)) (< (sockets.now-ms 0) deadline))
      (let
        [step-end (+ (sockets.now-ms 0) 50)]
        [limits (net.NetLimits (net.Deadline step-end) stop-server? 64)]
        [r
          (net.tcp-stream-read!
            stream
            (byte_buf.as-mut-bytes (&mut chunk))
            0
            64
            limits)]
        (match r.status
          [(Ok) (when r.eof? (set! done true))]
          [(Err e)
            (match e.kind
              [(TimedOut) unit]
              [_ (set! done true)])])))))

(define (serve-connection! [socket : net.TcpStream] [deadline : i64]) : unit
  (atomic.atomic-i64-fetch-add! (& control) 4 1)
  (with
    ([stream socket net.cleanup-tcp-stream])
    (let
      [keep-open : bool true]
      (while (and
        keep-open
        (not (stop-server?))
        (< (sockets.now-ms 0) deadline))
        (let
          [req (read-until-header-end! (&mut stream) deadline)]
          [head-end (find-header-end (& req))]
          (cond
            [(< head-end 0) (set! keep-open false)]
            [(has-prefix? (& req) "GET /hello ")
              (unless
                (send-all!
                  (&mut stream)
                  "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"
                  deadline)
                (record-server-error!)
                (set! keep-open false))]
            [(has-prefix? (& req) "GET /second ")
              (unless
                (send-all!
                  (&mut stream)
                  "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nworld"
                  deadline)
                (record-server-error!))
              (set! keep-open false)]
            [(has-prefix? (& req) "GET /close-after ")
              (unless
                (send-all!
                  (&mut stream)
                  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
                  deadline)
                (record-server-error!))
              (set! keep-open false)]
            [(has-prefix? (& req) "GET /unsolicited ")
              (unless
                (send-all!
                  (&mut stream)
                  "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
                  deadline)
                (record-server-error!)
                (set! keep-open false))
              (while (and
                keep-open
                (= (atomic.atomic-i64-load (& control) 8) 0)
                (not (stop-server?))
                (< (sockets.now-ms 0) deadline))
                (sleep-ms 5))
              (when
                (= (atomic.atomic-i64-load (& control) 8) 1)
                (unless
                  (send-all! (&mut stream) "X" deadline)
                  (record-server-error!))
                (atomic.atomic-i64-store! (& control) 8 2)
                (drain-until-close! (&mut stream) deadline))
              (set! keep-open false)]
            [(has-prefix? (& req) "POST /echo ")
              (let
                [body-acc : byte_buf.ByteBuf (byte_buf.new)]
                [chunk : byte_buf.ByteBuf
                  (byte_buf.from-array (__tl_make-array u8 64))]
                [limits
                  (net.NetLimits (net.Deadline deadline) stop-server? 1024)]
                (for [i (iterator.range head-end req.len)]
                  (set!
                    body-acc
                    (byte_buf.push body-acc (byte_buf.ref (& req) i))))
                (while (< body-acc.len 13)
                  (let
                    [r
                      (net.tcp-stream-read!
                        (&mut stream)
                        (byte_buf.as-mut-bytes (&mut chunk))
                        0
                        (- 13 body-acc.len)
                        limits)]
                    (match r.status
                      [(Err _)
                        (record-server-error!)
                        (set! keep-open false)
                        (break)]
                      [(Ok)
                        (when
                          (or r.eof? (= r.count 0))
                          (record-server-error!)
                          (set! keep-open false)
                          (break))
                        (for [i (iterator.range 0 r.count)]
                          (set!
                            body-acc
                            (byte_buf.push body-acc (byte_buf.ref (& chunk) i))))])))
                (when
                  keep-open
                  (let
                    [resp
                      (str_cat.str-cat
                        "HTTP/1.1 200 OK\r\nContent-Length: 18\r\nConnection: close\r\n\r\necho:"
                        (byte_buf.to-string body-acc))]
                    (unless
                      (send-all! (&mut stream) (& resp) deadline)
                      (record-server-error!)))))
              (set! keep-open false)]
            [(has-prefix? (& req) "GET /slow-head ")
              (drain-until-close! (&mut stream) deadline)
              (set! keep-open false)]
            [(has-prefix? (& req) "GET /slow-body ")
              (unless
                (send-all!
                  (&mut stream)
                  "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"
                  deadline)
                (record-server-error!))
              (drain-until-close! (&mut stream) deadline)
              (set! keep-open false)]
            [(has-prefix? (& req) "GET /cancel-head ")
              (atomic.atomic-i64-store! (& control) 3 1)
              (drain-until-close! (&mut stream) deadline)
              (set! keep-open false)]
            [(has-prefix? (& req) "GET /v6 ")
              (unless
                (send-all!
                  (&mut stream)
                  "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nipv6"
                  deadline)
                (record-server-error!))
              (set! keep-open false)]
            [else
              (record-server-error!)
              (set! keep-open false)])))))
  (atomic.atomic-i64-fetch-add! (& control) 5 1)
  (when
    (= (atomic.atomic-i64-load (& control) 4) 2)
    (atomic.atomic-i64-store! (& control) 9 1)))

(define (accept-once! [listener : (&mut net.TcpListener)] [deadline : i64]) : unit
  (let
    [slice-end (+ (sockets.now-ms 0) 40)]
    [eff
      (if (< slice-end deadline)
        slice-end
        deadline)]
    [limits (net.NetLimits (net.Deadline eff) stop-server? 64)]
    (match (net.tcp-listener-accept! listener limits)
      [(AcceptOk socket _) (serve-connection! socket deadline)]
      [(AcceptError e)
        (match e.kind
          [(or (TimedOut) (Canceled) (WouldBlock)) unit]
          [_ (record-server-error!)])])))

(define (server-worker [deadline : i64]) : i64
  (let
    [adapter (sockets.adapter)]
    [bind-limits (net.NetLimits (net.Deadline deadline) stop-server? 256)]
    (match (net.udp-bind adapter (loopback-v4 0) bind-limits)
      [(UdpError _)
        (atomic.atomic-i64-store! (& control) 7 -1)
        (atomic.atomic-i64-store! (& control) 0 -1)
        (atomic.atomic-i64-store! (& control) 1 0)
        (return 1)]
      [(UdpOk udp-sock)
        (with
          ([udp udp-sock net.cleanup-udp-socket])
          (let
            [udp-port
              (match (net.udp-local-address! (&mut udp))
                [(Address addr) (net.socket-addr-port addr)]
                [(AddressError _) -1])]
            (atomic.atomic-i64-store! (& control) 7 udp-port))
          (match (net.tcp-listener-bind adapter (loopback-v4 0) bind-limits)
            [(ListenerError _)
              (atomic.atomic-i64-store! (& control) 0 -1)
              (atomic.atomic-i64-store! (& control) 1 0)
              (return 2)]
            [(ListenerOk v4-sock)
              (with
                ([v4-listener v4-sock net.cleanup-tcp-listener])
                (let
                  [v4-port
                    (match (net.tcp-listener-local-address! (&mut v4-listener))
                      [(Address addr) (net.socket-addr-port addr)]
                      [(AddressError _) -1])]
                  (match (net.tcp-listener-bind
                    adapter
                    (loopback-v6 0)
                    bind-limits)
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
                            (accept-once! (&mut v4-listener) deadline)
                            (when
                              (and
                                (not (stop-server?))
                                (< (sockets.now-ms 0) deadline))
                              (accept-once! (&mut v6-listener) deadline)))))]
                    [(ListenerError _)
                      (atomic.atomic-i64-store! (& control) 1 0)
                      (atomic.atomic-i64-store! (& control) 0 v4-port)
                      (while (and
                        (not (stop-server?))
                        (< (sockets.now-ms 0) deadline))
                        (accept-once! (&mut v4-listener) deadline))])))
              42]))])))

(define next-dns-id : i64
  4096)

(define (entropy) : query.QueryId
  (+= next-dns-id 1)
  (query.FreshId (cast next-dns-id : u16)))

(define (make-caps) : query.Capabilities
  (query.Capabilities (sockets.adapter) entropy client-canceled?))

(define (make-resolver [udp-port : i64]) : resolver.Resolver
  (let
    [servers
      (array
        (config.Nameserver (ip.V4 (ip.ipv4 127 0 0 1)) (cast udp-port : u16) 0))]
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
    [(HttpUrlErr _) (io.panic "url parse failed")]))

(define (host-headers [host : String]) : http.HttpHeaders
  (http.headers-append
    (http.headers-empty)
    (http.HttpHeaderField
      (http.HttpHeaderName (byte_buf.from-string "host"))
      (http.HttpHeaderValue (byte_buf.from-string host))
      (http.HttpHeaderPublic))))

(defstruct BodyOutput
  (:cleanup drop-body-output)
  (text String)
  (disposition exchange.HttpExchangeDisposition (:owned)))

(define (drive-head-step [step : exchange.HttpExchangeHeadStep]) : exchange.HttpExchangeBody
  (match step
    [(HttpExchangeHeadPending _ next)
      (drive-head-step
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue)))]
    [(HttpExchangeInformational _ next)
      (drive-head-step
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue)))]
    [(HttpExchangeResponse resp) resp]
    [(HttpExchangeHeadFailed _) (io.panic "unexpected head failure")]))

(define (drive-body-step
  [step : exchange.HttpExchangeBodyStep]
  [acc : byte_buf.ByteBuf]
  [chunk : byte_buf.ByteBuf]) : BodyOutput
  (match step
    [(HttpExchangeBodyPending _ next)
      (let
        [next-step
          (exchange.exchange-body-step
            next
            (exchange.HttpExchangeContinue)
            (byte_buf.as-mut-bytes (&mut chunk)))]
        (drive-body-step next-step acc chunk))]
    [(HttpExchangeBodyData n next)
      (for [i (iterator.range 0 n)]
        (set! acc (byte_buf.push acc (byte_buf.ref (& chunk) i))))
      (let
        [next-step
          (exchange.exchange-body-step
            next
            (exchange.HttpExchangeContinue)
            (byte_buf.as-mut-bytes (&mut chunk)))]
        (drive-body-step next-step acc chunk))]
    [(HttpExchangeBodyComplete _ _ _ disp)
      (BodyOutput (byte_buf.to-string acc) disp)]
    [(HttpExchangeBodyFailed _) (io.panic "unexpected body failure")]))

(define (read-body [resp : exchange.HttpExchangeBody]) : BodyOutput
  (drive-body-step
    (exchange.HttpExchangeBodyPending (exchange.HttpExchangeAdvance) resp)
    (byte_buf.new)
    (byte_buf.from-array (__tl_make-array u8 128))))

(define (drive-upload-to-response
  [step : exchange.HttpExchangeHeadStep]
  [payload : (& payload str)]
  [payload-len : i64]) : exchange.HttpExchangeBody
  (match step
    [(HttpExchangeHeadPending _ next)
      (let
        [counts (exchange.exchange-head-counts (& next))]
        [view (byte_buf.str-as-bytes payload)]
        [empty-trailers (http.headers-empty)]
        [next-step
          (cond
            [(< counts.request-payload-consumed payload-len)
              (exchange.exchange-upload-step
                next
                (exchange.HttpExchangeContinue)
                (exchange.HttpExchangeUploadPush
                  (byte_buf.bytes-slice-view
                    view
                    counts.request-payload-consumed
                    (- payload-len counts.request-payload-consumed))))]
            [(not (exchange.exchange-upload-finish-accepted? (& next)))
              (exchange.exchange-upload-step
                next
                (exchange.HttpExchangeContinue)
                (exchange.HttpExchangeUploadFinish (& empty-trailers)))]
            [else
              (exchange.exchange-upload-step
                next
                (exchange.HttpExchangeContinue)
                (exchange.HttpExchangeUploadPoll))])]
        (drive-upload-to-response next-step payload payload-len))]
    [(HttpExchangeInformational _ next)
      (drive-upload-to-response
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        payload
        payload-len)]
    [(HttpExchangeResponse resp) resp]
    [(HttpExchangeHeadFailed _) (io.panic "upload head failed")]))

(define (drive-head-expect-signal
  [step : exchange.HttpExchangeHeadStep]
  [expected-timeout? : bool]) : unit
  (match step
    [(HttpExchangeHeadPending _ next)
      (drive-head-expect-signal
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        expected-timeout?)]
    [(HttpExchangeInformational _ next)
      (drive-head-expect-signal
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue))
        expected-timeout?)]
    [(HttpExchangeResponse resp)
      (exchange.exchange-abandon-body resp)
      (io.panic "expected head interruption")]
    [(HttpExchangeHeadFailed err)
      (expect
        (= err.phase (exchange.HttpExchangeResponseHead))
        "failed in response head")
      (match (& err.cause)
        [(HttpExchangeTransport signal)
          (if expected-timeout?
            (expect
              (= signal (body.HttpBodyTimeout))
              "expected response head timeout")
            (expect
              (= signal (body.HttpBodyCancelled))
              "expected response head cancel"))]
        [_ (io.panic "expected transport failure")])]))

(define (await-server [deadline : i64]) : i64
  (while (< (sockets.now-ms 0) deadline)
    (let
      [port (atomic.atomic-i64-load (& control) 0)]
      (when (!= port 0) (return port))
      (sleep-ms 5)))
  -1)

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

(define (run-client [v4-port : i64] [v6-port : i64] [udp-port : i64]) : i64
  (let
    [state (make-resolver udp-port)]
    [port-str (string.int->string v4-port)]
    [v4-host (str_cat.str-cat "127.0.0.1:" port-str)]
    [loop-host (str_cat.str-cat "loop.test:" port-str)]
    [expected-conns : i64 0]
    ;; 1. HTTPS fail-closed rejection (zero sockets opened).
    (let
      [https-url
        (parse-url (& (str_cat.str-cat "https://" v4-host "/secret?tok=1")))]
      (match (connector.connect-url!
        (&mut state)
        (& https-url)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr err)
          (expect
            (= err.phase (connector.HttpPhasePolicy))
            "https policy phase")
          (expect
            (= err.kind (connector.UnsupportedTransport))
            "https unsupported")
          (expect
            (string.eq err.origin (str_cat.str-cat "https://" v4-host))
            "https canonical origin only")]
        [(HttpConnectOk s)
          (connector.close-connected-stream s)
          (io.panic "https must be rejected")]))
    ;; 2. Real IPv4 GET + Keep-Alive + Idle Ready Probe + Reuse for second GET (conn #1).
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" loop-host "/hello")))]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.default-phase-deadlines)
          4
          16
          1024
          1024)]
      (match (connector.connect-url! (&mut state) (& u) cfg (make-caps))
        [(HttpConnectErr _) (io.panic "IPv4 loopback connect failed")]
        [(HttpConnectOk stream)
          (expect
            (=
              (net.address-family (connector.connected-stream-peer (& stream)))
              4)
            "IPv4 peer")
          (expect
            (=
              (net.socket-addr-port
                (connector.connected-stream-peer (& stream)))
              v4-port)
            "v4 port")
          (let
            [conn (connector.connected-stream-into-connection stream)]
            (match (exchange.exchange-start
              conn
              (http.HttpMethod (byte_buf.from-string "GET"))
              (http.HttpRequestTarget (byte_buf.from-string "/hello"))
              (host-headers (string.copy loop-host))
              (exchange.default-exchange-limits)
              (trailer_policy.trailer-policy-empty))
              [(HttpExchangeRejected _ c)
                (exchange.exchange-close c)
                (io.panic "GET /hello rejected")]
              [(HttpExchangeStarted pending)
                (let
                  [resp
                    (drive-head-step
                      (exchange.HttpExchangeHeadPending
                        (exchange.HttpExchangeAdvance)
                        pending))]
                  [out (read-body resp)]
                  (expect (string.eq out.text "hello") "GET /hello body")
                  (match out.disposition
                    [(HttpExchangeClosed)
                      (io.panic "expected reusable connection after /hello")]
                    [(HttpExchangeReusable idle)
                      (match (exchange.exchange-connection-probe-idle! idle)
                        [(HttpExchangeIdleReady reused)
                          (match (exchange.exchange-start
                            reused
                            (http.HttpMethod (byte_buf.from-string "GET"))
                            (http.HttpRequestTarget
                              (byte_buf.from-string "/second"))
                            (host-headers (string.copy loop-host))
                            (exchange.default-exchange-limits)
                            (trailer_policy.trailer-policy-empty))
                            [(HttpExchangeRejected _ c)
                              (exchange.exchange-close c)
                              (io.panic "GET /second rejected")]
                            [(HttpExchangeStarted p2)
                              (let
                                [r2
                                  (drive-head-step
                                    (exchange.HttpExchangeHeadPending
                                      (exchange.HttpExchangeAdvance)
                                      p2))]
                                [out2 (read-body r2)]
                                (expect
                                  (string.eq out2.text "world")
                                  "reused GET /second body")
                                (match out2.disposition
                                  [(HttpExchangeClosed) unit]
                                  [(HttpExchangeReusable c)
                                    (exchange.exchange-close c)
                                    (io.panic "Connection: close must close")]))])]
                        [(HttpExchangeIdleClosed)
                          (io.panic "expected ready idle probe")]
                        [(HttpExchangeIdleUnexpectedData)
                          (io.panic "expected ready idle probe")])]))]))]))
    ;; 3. Idle Closed Probe after peer closes keep-alive socket (conn #2).
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/close-after")))]
      (match (connector.connect-url!
        (&mut state)
        (& u)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr _) (io.panic "connect /close-after failed")]
        [(HttpConnectOk stream)
          (match (exchange.exchange-start
            (connector.connected-stream-into-connection stream)
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/close-after"))
            (host-headers (string.copy v4-host))
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "/close-after rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp
                  (drive-head-step
                    (exchange.HttpExchangeHeadPending
                      (exchange.HttpExchangeAdvance)
                      pending))]
                [out (read-body resp)]
                (expect (string.eq out.text "ok") "/close-after body")
                (match out.disposition
                  [(HttpExchangeClosed)
                    (io.panic "expected reusable before peer close")]
                  [(HttpExchangeReusable idle)
                    (while (= (atomic.atomic-i64-load (& control) 9) 0)
                      (sleep-ms 5))
                    (sleep-ms 10)
                    (match (exchange.exchange-connection-probe-idle! idle)
                      [(HttpExchangeIdleClosed) unit]
                      [(HttpExchangeIdleReady c)
                        (exchange.exchange-close c)
                        (io.panic "expected idle closed after peer FIN")]
                      [(HttpExchangeIdleUnexpectedData)
                        (io.panic "expected idle closed, not data")])]))])]))
    ;; 4. Idle UnexpectedData Probe after peer sends unsolicited byte (conn #3).
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/unsolicited")))]
      (match (connector.connect-url!
        (&mut state)
        (& u)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr _) (io.panic "connect /unsolicited failed")]
        [(HttpConnectOk stream)
          (match (exchange.exchange-start
            (connector.connected-stream-into-connection stream)
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/unsolicited"))
            (host-headers (string.copy v4-host))
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "/unsolicited rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp
                  (drive-head-step
                    (exchange.HttpExchangeHeadPending
                      (exchange.HttpExchangeAdvance)
                      pending))]
                [out (read-body resp)]
                (expect (string.eq out.text "ok") "/unsolicited body")
                (match out.disposition
                  [(HttpExchangeClosed)
                    (io.panic "expected reusable before unsolicited byte")]
                  [(HttpExchangeReusable idle)
                    (atomic.atomic-i64-store! (& control) 8 1)
                    (while (!= (atomic.atomic-i64-load (& control) 8) 2)
                      (sleep-ms 5))
                    (sleep-ms 10)
                    (match (exchange.exchange-connection-probe-idle! idle)
                      [(HttpExchangeIdleUnexpectedData) unit]
                      [(HttpExchangeIdleReady c)
                        (exchange.exchange-close c)
                        (io.panic "expected unexpected data on idle probe")]
                      [(HttpExchangeIdleClosed)
                        (io.panic "expected unexpected data, not closed")])]))])]))
    ;; 5. Real POST upload over TcpStream with explicit request-write phase limits (conn #4).
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/echo")))]
      [payload : String "payload-12345"]
      [post-deadlines
        (connector.HttpPhaseDeadlines
          2000
          3000
          4000
          5000
          5000
          10000
          (connector.HttpOverallDurationMs 15000))]
      [post-cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          post-deadlines
          4
          16
          1024
          1024)]
      (match (connector.connect-url! (&mut state) (& u) post-cfg (make-caps))
        [(HttpConnectErr _) (io.panic "connect /echo failed")]
        [(HttpConnectOk stream)
          (let
            [ts (connector.connected-stream-timestamps (& stream))]
            (expect
              (and
                (<= ts.started-ms ts.dns-completed-ms)
                (<= ts.dns-completed-ms ts.connected-ms))
              "monotonic connect timestamps")
            (connector.connected-stream-set-limits!
              (&mut stream)
              (connector.request-write-limits
                (& post-deadlines)
                (sockets.now-ms 0)
                ts.overall-deadline
                client-canceled?
                1024)))
          (match (exchange.exchange-start-upload
            (connector.connected-stream-into-connection stream)
            (http.HttpMethod (byte_buf.from-string "POST"))
            (http.HttpRequestTarget (byte_buf.from-string "/echo"))
            (host-headers (string.copy v4-host))
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty)
            (http.HttpRequestBodyFixed 13)
            (encode.default-request-body-limits))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "POST /echo rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp
                  (drive-upload-to-response
                    (exchange.HttpExchangeHeadPending
                      (exchange.HttpExchangeAdvance)
                      pending)
                    (& payload)
                    13)]
                [out (read-body resp)]
                (expect
                  (string.eq out.text "echo:payload-12345")
                  "POST /echo response")
                (match out.disposition
                  [(HttpExchangeClosed) unit]
                  [(HttpExchangeReusable c)
                    (exchange.exchange-close c)
                    (io.panic "POST Connection: close must close")]))])]))
    ;; 6. Distinct DNS timeout on silent local UDP server (zero TCP connections).
    (let
      [u
        (parse-url (& (str_cat.str-cat "http://silent-dns.test:" port-str "/")))]
      [cfg
        (connector.HttpConnectorConfig
          (connector.HttpPlainTcp)
          (policy.OnlyV4)
          (connector.HttpPhaseDeadlines
            150
            5000
            5000
            5000
            5000
            10000
            (connector.HttpNoOverallDeadline))
          2
          4
          128
          128)]
      (match (connector.connect-url! (&mut state) (& u) cfg (make-caps))
        [(HttpConnectErr err)
          (expect
            (= err.phase (connector.HttpPhaseDns))
            "silent DNS fails in DNS phase")
          (expect (= err.kind (connector.TimedOut)) "silent DNS times out")
          (expect
            (= err.disposition (connector.HttpDispositionNotOpened))
            "no TCP socket opened")]
        [(HttpConnectOk s)
          (connector.close-connected-stream s)
          (io.panic "expected DNS timeout")]))
    ;; 7. Distinct response-header timeout on /slow-head (conn #5).
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/slow-head")))]
      (match (connector.connect-url!
        (&mut state)
        (& u)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr _) (io.panic "connect /slow-head failed")]
        [(HttpConnectOk stream)
          (let
            [conn (connector.connected-stream-into-connection stream)]
            (match (exchange.exchange-start
              conn
              (http.HttpMethod (byte_buf.from-string "GET"))
              (http.HttpRequestTarget (byte_buf.from-string "/slow-head"))
              (host-headers (string.copy v4-host))
              (exchange.default-exchange-limits)
              (trailer_policy.trailer-policy-empty))
              [(HttpExchangeRejected _ c)
                (exchange.exchange-close c)
                (io.panic "/slow-head rejected")]
              [(HttpExchangeStarted pending)
                (let
                  [tight-deadlines
                    (connector.HttpPhaseDeadlines
                      5000
                      5000
                      5000
                      120
                      5000
                      10000
                      (connector.HttpNoOverallDeadline))]
                  [hd-limits
                    (connector.response-header-limits
                      (& tight-deadlines)
                      (sockets.now-ms 0)
                      (net.NoDeadline)
                      client-canceled?
                      256)]
                  (match (exchange.exchange-head-step
                    pending
                    (exchange.HttpExchangeContinue))
                    [(HttpExchangeHeadPending _ next)
                      (exchange.exchange-pending-set-limits!
                        (&mut next)
                        hd-limits)
                      (drive-head-expect-signal
                        (exchange.HttpExchangeHeadPending
                          (exchange.HttpExchangeAdvance)
                          next)
                        true)]
                    [(HttpExchangeInformational _ p)
                      (exchange.exchange-abandon-head p)
                      (io.panic "unexpected informational")]
                    [(HttpExchangeResponse b)
                      (exchange.exchange-abandon-body b)
                      (io.panic "unexpected response on /slow-head")]
                    [(HttpExchangeHeadFailed _)
                      (io.panic "write head failed on /slow-head")]))]))]))
    ;; 8. Distinct response-body-idle timeout on /slow-body (conn #6).
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/slow-body")))]
      (match (connector.connect-url!
        (&mut state)
        (& u)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr _) (io.panic "connect /slow-body failed")]
        [(HttpConnectOk stream)
          (match (exchange.exchange-start
            (connector.connected-stream-into-connection stream)
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/slow-body"))
            (host-headers (string.copy v4-host))
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "/slow-body rejected")]
            [(HttpExchangeStarted pending)
              (let
                [resp
                  (drive-head-step
                    (exchange.HttpExchangeHeadPending
                      (exchange.HttpExchangeAdvance)
                      pending))]
                [buf (byte_buf.from-array (__tl_make-array u8 32))]
                [tight-deadlines
                  (connector.HttpPhaseDeadlines
                    5000
                    5000
                    5000
                    5000
                    120
                    10000
                    (connector.HttpNoOverallDeadline))]
                (match (exchange.exchange-body-step
                  resp
                  (exchange.HttpExchangeContinue)
                  (byte_buf.as-mut-bytes (&mut buf)))
                  [(HttpExchangeBodyData n next)
                    (expect (= n 3) "read initial 3 bytes of /slow-body")
                    (let
                      [now (sockets.now-ms 0)]
                      [body-ov
                        (connector.response-body-overall-deadline
                          (& tight-deadlines)
                          now
                          (net.NoDeadline))]
                      [step-limits
                        (connector.response-body-step-limits
                          (& tight-deadlines)
                          now
                          body-ov
                          (net.NoDeadline)
                          client-canceled?
                          256)]
                      (exchange.exchange-body-set-limits!
                        (&mut next)
                        step-limits)
                      (match (exchange.exchange-body-step
                        next
                        (exchange.HttpExchangeContinue)
                        (byte_buf.as-mut-bytes (&mut buf)))
                        [(HttpExchangeBodyFailed err)
                          (expect
                            (= err.phase (exchange.HttpExchangeResponseBody))
                            "failed in response body")]
                        [(HttpExchangeBodyPending _ b)
                          (exchange.exchange-abandon-body b)
                          (io.panic "expected body idle timeout")]
                        [(HttpExchangeBodyData _ b)
                          (exchange.exchange-abandon-body b)
                          (io.panic "expected body idle timeout")]
                        [(HttpExchangeBodyComplete _ _ _ d)
                          (exchange.exchange-drop-disposition d)
                          (io.panic "expected body idle timeout")]))]
                  [(HttpExchangeBodyPending _ b)
                    (exchange.exchange-abandon-body b)
                    (io.panic "expected initial 3 bytes")]
                  [(HttpExchangeBodyComplete _ _ _ d)
                    (exchange.exchange-drop-disposition d)
                    (io.panic "expected initial 3 bytes")]
                  [(HttpExchangeBodyFailed _)
                    (io.panic "unexpected failure reading initial 3 bytes")]))])]))
    ;; 9. Real cancellation: pre-connect + mid-exchange on /cancel-head (conn #7).
    (atomic.atomic-i64-store! (& control) 3 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/hello")))]
      (match (connector.connect-url!
        (&mut state)
        (& u)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr err)
          (expect (= err.kind (connector.Canceled)) "pre-connect cancellation")]
        [(HttpConnectOk s)
          (connector.close-connected-stream s)
          (io.panic "canceled connect must fail")]))
    (atomic.atomic-i64-store! (& control) 3 0)
    (+= expected-conns 1)
    (let
      [u (parse-url (& (str_cat.str-cat "http://" v4-host "/cancel-head")))]
      (match (connector.connect-url!
        (&mut state)
        (& u)
        (connector.default-connector-config)
        (make-caps))
        [(HttpConnectErr _) (io.panic "connect /cancel-head failed")]
        [(HttpConnectOk stream)
          (match (exchange.exchange-start
            (connector.connected-stream-into-connection stream)
            (http.HttpMethod (byte_buf.from-string "GET"))
            (http.HttpRequestTarget (byte_buf.from-string "/cancel-head"))
            (host-headers (string.copy v4-host))
            (exchange.default-exchange-limits)
            (trailer_policy.trailer-policy-empty))
            [(HttpExchangeRejected _ c)
              (exchange.exchange-close c)
              (io.panic "/cancel-head rejected")]
            [(HttpExchangeStarted pending)
              (drive-head-expect-signal
                (exchange.HttpExchangeHeadPending
                  (exchange.HttpExchangeAdvance)
                  pending)
                false)])]))
    (atomic.atomic-i64-store! (& control) 3 0)
    ;; 10. Real IPv6 loopback GET when IPv6 loopback is available on host.
    (when
      (> v6-port 0)
      (+= expected-conns 1)
      (let
        [v6-host (str_cat.str-cat "[::1]:" (string.int->string v6-port))]
        [u6 (parse-url (& (str_cat.str-cat "http://" v6-host "/v6")))]
        (match (connector.connect-url!
          (&mut state)
          (& u6)
          (connector.default-connector-config)
          (make-caps))
          [(HttpConnectErr _) (io.panic "IPv6 loopback connect failed")]
          [(HttpConnectOk stream)
            (expect
              (=
                (net.address-family
                  (connector.connected-stream-peer (& stream)))
                6)
              "IPv6 peer")
            (expect
              (=
                (net.socket-addr-port
                  (connector.connected-stream-peer (& stream)))
                v6-port)
              "v6 port")
            (match (exchange.exchange-start
              (connector.connected-stream-into-connection stream)
              (http.HttpMethod (byte_buf.from-string "GET"))
              (http.HttpRequestTarget (byte_buf.from-string "/v6"))
              (host-headers v6-host)
              (exchange.default-exchange-limits)
              (trailer_policy.trailer-policy-empty))
              [(HttpExchangeRejected _ c)
                (exchange.exchange-close c)
                (io.panic "IPv6 GET rejected")]
              [(HttpExchangeStarted pending)
                (let
                  [resp
                    (drive-head-step
                      (exchange.HttpExchangeHeadPending
                        (exchange.HttpExchangeAdvance)
                        pending))]
                  [out (read-body resp)]
                  (expect (string.eq out.text "ipv6") "IPv6 response body")
                  (match out.disposition
                    [(HttpExchangeClosed) unit]
                    [(HttpExchangeReusable c)
                      (exchange.exchange-close c)
                      (io.panic "IPv6 Connection: close must close")]))])])))
    ;; 11. Strict finite-progress validation check.
    (match (exchange.exchange-map-net-io
      (net.NetIoResult 0 false false (net.Ok) (net.NoPeer))
      16
      true)
      [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
      [_ (io.panic "zero progress must fail")])
    (match (exchange.exchange-map-net-io
      (net.NetIoResult 17 false false (net.Ok) (net.NoPeer))
      16
      false)
      [(HttpExchangeTerminal (HttpBodyIoFailure)) unit]
      [_ (io.panic "out-of-range progress must fail")])
    expected-conns))

(define (main) : i64
  (atomic.atomic-i64-store! (& control) 1 -2)
  (let
    [now (sockets.now-ms 0)]
    [deadline (+ now 30000)]
    ;; Taken before the server thread opens anything: after the join every
    ;; client, connector, resolver and server socket must be closed again.
    [baseline-fds : i64 (open-fds)]
    (when (< now 0) (return 30))
    (expect (>= baseline-fds 0) "readable fd baseline")
    (match (unsafe
      (thread.spawn server-worker deadline))
      [(ThreadSpawnErr _) 31]
      [(ThreadSpawnOk handle)
        (let
          [v4-port (await-server deadline)]
          [v6-port (atomic.atomic-i64-load (& control) 1)]
          [udp-port (atomic.atomic-i64-load (& control) 7)]
          [expected
            (if (and (> v4-port 0) (> udp-port 0))
              (run-client v4-port v6-port udp-port)
              -1)]
          (atomic.atomic-i64-store! (& control) 2 1)
          (let
            [peer
              (thread.join-result-value-or
                (unsafe
                  (thread.join handle))
                -1)]
            [accepted (atomic.atomic-i64-load (& control) 4)]
            [closed (atomic.atomic-i64-load (& control) 5)]
            [errs (atomic.atomic-i64-load (& control) 6)]
            (when (or (< expected 0) (!= peer 42)) (return 32))
            (expect (= errs 0) "server observed zero errors")
            (expect
              (= accepted expected)
              "server accepted exact connection count")
            (expect
              (= closed expected)
              "server closed every connection cleanly")
            ;; Linux fd count returns to baseline. Compared only after the
            ;; join so the server's last close cannot race the count.
            (expect (= (open-fds) baseline-fds) "no leaked file descriptors")
            42))])))