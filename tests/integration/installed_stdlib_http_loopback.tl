;# Installed-compiler plain HTTP/1.1 over the embedded stdlib: one GET from
;# stdlib.net.http_connector and http_exchange to a loopback listener thread.
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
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

;; Slot 0: listener port (0 while starting, -1 on failure).
(define control : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

(define (never?) : bool
  false)

(define (limits [deadline : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline deadline) never? 1024))

(define (header-end? [data : (& byte_buf.ByteBuf)]) : bool
  (for [i (iterator.range 3 data.len)]
    (when
      (and
        (= (byte_buf.ref data (- i 3)) 13)
        (= (byte_buf.ref data (- i 2)) 10)
        (= (byte_buf.ref data (- i 1)) 13)
        (= (byte_buf.ref data i) 10))
      (return true)))
  false)

;; Read one request head, then answer it and let the cleanup close the stream.
(define (serve! [stream : (&mut net.TcpStream)] [deadline : i64]) : i64
  (let
    [head (byte_buf.new)]
    [chunk (byte_buf.from-array (__tl_make-array u8 256))]
    (while (and (not (header-end? (& head))) (< head.len 4096))
      (let
        [r
          (net.tcp-stream-read!
            stream
            (byte_buf.as-mut-bytes (&mut chunk))
            0
            256
            (limits deadline))]
        (when
          (or (not (net.status-ok? r.status)) r.eof? (= r.count 0))
          (return 3))
        (for [i (iterator.range 0 r.count)]
          (set! head (byte_buf.push head (byte_buf.ref (& chunk) i))))))
    (let
      [reply
        (byte_buf.str-as-bytes
          "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello")]
      [n (byte_buf.bytes-length reply)]
      [sent (net.tcp-stream-write-all! stream reply 0 n (limits deadline))]
      (if (and (net.status-ok? sent.status) (= sent.count n))
        42
        4))))

(define (server [deadline : i64]) : i64
  (match (net.tcp-listener-bind
    (sockets.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
    (limits deadline))
    [(ListenerError _)
      (atomic.atomic-i64-store! (& control) 0 -1)
      1]
    [(ListenerOk socket)
      (with
        ([listener socket net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut listener))
          [(Address addr)
            (atomic.atomic-i64-store! (& control) 0 (net.socket-addr-port addr))]
          [(AddressError _) (atomic.atomic-i64-store! (& control) 0 -1)])
        (match (net.tcp-listener-accept! (&mut listener) (limits deadline))
          [(AcceptOk peer _)
            (with
              ([stream peer net.cleanup-tcp-stream])
              (serve! (&mut stream) deadline))]
          [(AcceptError _) 2]))]))

(define (await-port [deadline : i64]) : i64
  (while (< (sockets.now-ms 0) deadline)
    (let
      [port (atomic.atomic-i64-load (& control) 0)]
      (when (!= port 0) (return port))
      (match (time.sleep-ms 5)
        [(time.OkTimeUnit) unit]
        [(time.ErrTimeUnit _) unit])))
  -1)

(define (entropy) : query.QueryId
  (query.FreshId 4097))

(define (make-resolver) : resolver.Resolver
  (let
    [servers (array (config.Nameserver (ip.V4 (ip.ipv4 127 0 0 1)) 53 0))]
    [suffixes (array "test.")]
    (match (resolver.open
      (config.from-explicit
        (& servers)
        (& suffixes)
        (byte_buf.str-as-bytes "")
        1000)
      0)
      [(Opened state) state]
      [(OpenFailed _) (io.panic "resolver open failed")])))

(defstruct BodyOutput
  (:cleanup drop-body-output)
  (text String)
  (disposition exchange.HttpExchangeDisposition (:owned)))

(define (drive-head [step : exchange.HttpExchangeHeadStep]) : exchange.HttpExchangeBody
  (match step
    [(HttpExchangeHeadPending _ next)
      (drive-head
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue)))]
    [(HttpExchangeInformational _ next)
      (drive-head
        (exchange.exchange-head-step next (exchange.HttpExchangeContinue)))]
    [(HttpExchangeResponse resp) resp]
    [(HttpExchangeHeadFailed _) (io.panic "response head failed")]))

(define (drive-body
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
        (drive-body next-step acc chunk))]
    [(HttpExchangeBodyData n next)
      (for [i (iterator.range 0 n)]
        (set! acc (byte_buf.push acc (byte_buf.ref (& chunk) i))))
      (let
        [next-step
          (exchange.exchange-body-step
            next
            (exchange.HttpExchangeContinue)
            (byte_buf.as-mut-bytes (&mut chunk)))]
        (drive-body next-step acc chunk))]
    [(HttpExchangeBodyComplete _ _ _ disp)
      (BodyOutput (byte_buf.to-string acc) disp)]
    [(HttpExchangeBodyFailed _) (io.panic "response body failed")]))

(define (client [port : i64]) : i64
  (let
    [state (make-resolver)]
    [host (str_cat.str-cat "127.0.0.1:" (string.int->string port))]
    [target
      (match (url.parse-http-url
        (& (str_cat.str-cat "http://" (string.copy host) "/hello"))
        (url.default-url-limits))
        [(HttpUrlOk u) u]
        [(HttpUrlErr _) (return 10)])]
    [settings
      (connector.HttpConnectorConfig
        (connector.HttpPlainTcp)
        (policy.OnlyV4)
        (connector.HttpPhaseDeadlines
          5000
          5000
          5000
          5000
          5000
          5000
          (connector.HttpNoOverallDeadline))
        1
        16
        1024
        1024)]
    (match (connector.connect-url!
      (&mut state)
      (& target)
      settings
      (query.Capabilities (sockets.adapter) entropy never?))
      [(HttpConnectErr _) 11]
      [(HttpConnectOk stream)
        (match (exchange.exchange-start
          (connector.connected-stream-into-connection stream)
          (http.HttpMethod (byte_buf.from-string "GET"))
          (http.HttpRequestTarget (byte_buf.from-string "/hello"))
          (http.headers-append
            (http.headers-empty)
            (http.HttpHeaderField
              (http.HttpHeaderName (byte_buf.from-string "host"))
              (http.HttpHeaderValue (byte_buf.from-string host))
              (http.HttpHeaderPublic)))
          (exchange.default-exchange-limits)
          (trailer_policy.trailer-policy-empty))
          [(HttpExchangeRejected _ c)
            (exchange.exchange-close c)
            12]
          [(HttpExchangeStarted pending)
            (let
              [out
                (drive-body
                  (exchange.HttpExchangeBodyPending
                    (exchange.HttpExchangeAdvance)
                    (drive-head
                      (exchange.HttpExchangeHeadPending
                        (exchange.HttpExchangeAdvance)
                        pending)))
                  (byte_buf.new)
                  (byte_buf.from-array (__tl_make-array u8 128)))]
              [body-ok? (string.eq out.text "hello")]
              (match out.disposition
                [(HttpExchangeClosed)
                  (if body-ok?
                    42
                    13)]
                [(HttpExchangeReusable c)
                  (exchange.exchange-close c)
                  14]))])])))

(define (main) : i64
  (let
    [deadline (+ (sockets.now-ms 0) 10000)]
    (match (unsafe
      (thread.spawn server deadline))
      [(ThreadSpawnErr _) 20]
      [(ThreadSpawnOk handle)
        (let
          [port (await-port deadline)]
          [result
            (if (> port 0)
              (client port)
              21)]
          [served
            (thread.join-result-value-or
              (unsafe
                (thread.join handle))
              -1)]
          (cond
            [(!= result 42) result]
            [(!= served 42) (+ 30 served)]
            [else 42]))])))