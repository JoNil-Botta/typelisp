;# Installed-compiler plain HTTP/1.1 over the embedded stdlib: one GET through
;# the public stdlib.net.http_client to a loopback listener thread.
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_client as client)
(import stdlib.net.http_types as http)
(import stdlib.net.ip)
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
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

(defenum Drained
  (DrainedOk byte_buf.ByteBuf)
  (DrainedFailed))

;; Read the whole body through a 128-byte staging view.
(define (drain
  [http-client : (&mut client.HttpClient)]
  [response : client.HttpClientResponse]
  [scratch : (&mut bytes)]
  [acc : byte_buf.ByteBuf]) : Drained
  (match (client.response-read!
    http-client
    response
    scratch
    (query.Capabilities (sockets.adapter) entropy never?))
    [(ClientReadData count next)
      (let
        [grown : byte_buf.ByteBuf acc]
        (for [i (iterator.range 0 count)]
          (set! grown (byte_buf.push grown (byte_buf.bytes-ref scratch i))))
        (drain http-client next scratch grown))]
    [(ClientReadComplete _) (DrainedOk acc)]
    [(ClientReadFailed _) (DrainedFailed)]))

;; GET /hello and require status 200 with body "hello".
(define (fetch
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [target : url.HttpUrl]) : i64
  (let
    [headers (http.headers-empty)]
    (match (client.client-request
      http-client
      (http.HttpMethod (byte_buf.from-string "GET"))
      target
      (& headers)
      (http.HttpRequestBodyNone))
      [(HttpClientRequestRejected _) 12]
      [(HttpClientRequestOk request)
        (match (client.client-send!
          http-client
          state
          request
          (client.ClientNoBody)
          (query.Capabilities (sockets.adapter) entropy never?))
          [(HttpClientFailed _) 13]
          [(HttpClientOk response)
            (let
              [status : i64 (client.response-head (& response)).status.code]
              [scratch : byte_buf.ByteBuf
                (byte_buf.from-array (__tl_make-array u8 128))]
              (match (drain
                http-client
                response
                (byte_buf.as-mut-bytes (&mut scratch))
                (byte_buf.new))
                [(DrainedOk body)
                  (cond
                    [(!= status 200) 14]
                    [(string.eq (byte_buf.to-string body) "hello") 42]
                    [else 15])]
                [(DrainedFailed) 16]))])])))

(define (get-hello [port : i64]) : i64
  (let
    [state (make-resolver)]
    [target
      (match (url.parse-http-url
        (&
          (str_cat.str-cat
            "http://127.0.0.1:"
            (string.int->string port)
            "/hello"))
        (url.default-url-limits))
        [(HttpUrlOk u) u]
        [(HttpUrlErr _) (return 10)])]
    (match (client.client-new (client.default-client-config))
      [(HttpClientRejected _) 11]
      [(HttpClientReady value)
        (let
          [http-client value]
          [result (fetch (&mut http-client) (&mut state) target)]
          (client.client-close http-client)
          result)])))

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
              (get-hello port)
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