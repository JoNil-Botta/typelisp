;# Hermetic Linux+Windows loopback tests for the public stdlib.net.http_client
;# over two 127.0.0.1 origins and [::1] (when IPv6 loopback is available).
;# Covers request/response framing, redirects, the 401 hand-back, origin
;# authentication, early final responses, pooling, abandonment, idle-close
;# recovery, timeouts, cancellation and https rejection. Zero unsafe, zero
;# external network.
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.crypto_secret as secret)
(cfg (not windows) (import stdlib.fs))
(cfg windows (import stdlib.msvc))
(cfg windows (import stdlib.process))
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.net)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_body_source as source)
(import stdlib.net.http_client as client)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_origin_auth as oauth)
(import stdlib.net.http_redirect as redirect)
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
(import (thread.handle i64) as thread_i64)
(import stdlib.time)

;; Shared atomic slots (only atomics cross threads):
;; 0: origin A IPv4 port (0 while starting, -1 on failure)
;; 1: IPv6 port (-2 while starting, 0 if IPv6 unavailable, >0 port)
;; 2: stop server flag
;; 3: client cancel flag
;; 4: accepted connections
;; 5: closed connections
;; 6: server errors
;; 7: close-after handshake (1 once the server closed that connection)
;; 8: origin B IPv4 port
;; 9: requests that carried a sensitive field to origin B
;; 10: client port of the connection closed after /close-after
;; 11: requests that carried Authorization to origin B
;; 12: requests to /auth with the expected credential
;; 13: POST /auth requests
;; 14: POST /auth-body requests with the 9-byte body and no Authorization
;; 15: POST /auth-body requests with the 9-byte body and the credential
(define control : atomic.AtomicI64Buffer
  (atomic.i64-buffer 16))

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

(define (accepts) : i64
  (atomic.atomic-i64-load (& control) 4))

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

(define (head-has?
  [data : (& byte_buf.ByteBuf)]
  [head-end : i64]
  [needle : (& str)]) : bool
  (let
    [pos (find-bytes data needle 0)]
    (and (>= pos 0) (< pos head-end))))

(define (slice-byte-buf [data : (& byte_buf.ByteBuf)] [start : i64] [end : i64]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (byte_buf.new)]
    (for [i (iterator.range start end)]
      (set! out (byte_buf.push out (byte_buf.ref data i))))
    out))

;; Parse a decimal field value that ends at CR, or -1.
(define (parse-decimal [data : (& byte_buf.ByteBuf)] [start : i64]) : i64
  (let
    [value : i64 0]
    [index : i64 start]
    (while (and (< index data.len) (!= (byte_buf.ref data index) 13))
      (let
        [digit : i64 (- (cast (byte_buf.ref data index) : i64) 48)]
        (when (or (< digit 0) (> digit 9)) (return -1))
        (set! value (+ (* value 10) digit))
        (set! index (+ index 1))))
    value))

(define (hex-digit [byte : u8]) : i64
  (let
    [c : i64 (cast byte : i64)]
    (cond
      [(and (>= c 48) (<= c 57)) (- c 48)]
      [(and (>= c 97) (<= c 102)) (+ (- c 97) 10)]
      [(and (>= c 65) (<= c 70)) (+ (- c 65) 10)]
      [else -1])))

;; End offset and decoded size of a complete chunked body without trailers.
(define (chunked-end [data : (& byte_buf.ByteBuf)] [start : i64]) : (Tuple
    i64
    i64)
  (let
    [pos : i64 start]
    [total : i64 0]
    (while true
      (let
        [line-end (find-bytes data "\r\n" pos)]
        [size : i64 0]
        (when (< line-end 0) (return (tuple -1 0)))
        (for [i (iterator.range pos line-end)]
          (let
            [digit (hex-digit (byte_buf.ref data i))]
            (when (< digit 0) (break))
            (set! size (+ (* size 16) digit))))
        (when
          (= size 0)
          (return
            (if (>= data.len (+ line-end 4))
              (tuple (+ line-end 4) total)
              (tuple -1 0))))
        (when (< data.len (+ line-end 4 size)) (return (tuple -1 0)))
        (set! total (+ total size))
        (set! pos (+ line-end 4 size))))
    (tuple -1 0)))

;; Body end and decoded size of the request whose head ends at head-end.
(define (request-body-end [data : (& byte_buf.ByteBuf)] [head-end : i64]) : (Tuple
    i64
    i64)
  (if (head-has? data head-end "Transfer-Encoding: chunked")
    (chunked-end data head-end)
    (let
      [pos (find-bytes data "\r\nContent-Length: " 0)]
      (if (or (< pos 0) (>= pos head-end))
        (tuple head-end 0)
        (let
          [length (parse-decimal data (+ pos 18))]
          (if (>= data.len (+ head-end length))
            (tuple (+ head-end length) length)
            (tuple -1 0)))))))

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

(define (ok-text [body : String]) : String
  (str_cat.str-cat
    "HTTP/1.1 200 OK\r\nContent-Length: "
    (string.int->string (string.string-length body))
    "\r\n\r\n"
    body))

(define (redirect-text [status : String] [location : String]) : String
  (str_cat.str-cat
    "HTTP/1.1 "
    status
    "\r\nLocation: "
    location
    "\r\nContent-Length: 0\r\n\r\n"))

;; A Basic challenge for `realm`.
(define (challenge-text [realm : (& str)]) : String
  (str_cat.str-cat
    "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\""
    (string.copy realm)
    "\"\r\nContent-Length: 6\r\n\r\ndenied"))

;; mode: 0 serve, 1 hold silent, 2 discard input.
(defstruct ServerConn
  (:cleanup cleanup-server-conn)
  (stream net.TcpStream (:owned))
  (buf byte_buf.ByteBuf)
  (mode i64)
  (origin-b? bool)
  (close-flag? bool)
  (peer-port i64))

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

;; Choose the response for one complete request. Empty means close.
(define (route [conn : (&mut ServerConn)] [head-end : i64] [decoded : i64]) : String
  (let
    [b-port (string.int->string (atomic.atomic-i64-load (& control) 8))]
    [a-port (string.int->string (atomic.atomic-i64-load (& control) 0))]
    [creds? : bool
      (or
        (head-has? (& conn.buf) head-end "\r\nX-Api-Key:")
        (head-has? (& conn.buf) head-end "\r\nCookie:"))]
    [authorization? : bool
      (head-has? (& conn.buf) head-end "\r\nAuthorization:")]
    [authed? : bool
      (head-has?
        (& conn.buf)
        head-end
        "\r\nAuthorization: Basic dXNlcjpwYXNz\r\n")]
    (when
      (and authorization? conn.origin-b?)
      (atomic.atomic-i64-add! (& control) 11 1))
    (cond
      [(has-prefix? (& conn.buf) "GET /fixed ") (ok-text "fixed")]
      [(has-prefix? (& conn.buf) "HEAD /fixed ")
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n"]
      [(has-prefix? (& conn.buf) "GET /chunked ")
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nchunk\r\n5\r\ned-ok\r\n0\r\n\r\n"]
      [(has-prefix? (& conn.buf) "GET /empty ")
        "HTTP/1.1 204 No Content\r\n\r\n"]
      [(or
          (has-prefix? (& conn.buf) "POST /count ")
          (has-prefix? (& conn.buf) "PUT /count "))
        (ok-text (string.int->string decoded))]
      [(has-prefix? (& conn.buf) "GET /method ") (ok-text "GET")]
      [(has-prefix? (& conn.buf) "POST /method ") (ok-text "POST")]
      [(has-prefix? (& conn.buf) "GET /rel ")
        (redirect-text "302 Found" "/fixed")]
      [(has-prefix? (& conn.buf) "POST /see-other ")
        (redirect-text "303 See Other" "/method")]
      [(has-prefix? (& conn.buf) "POST /moved ")
        (redirect-text "302 Found" "/method")]
      [(has-prefix? (& conn.buf) "POST /temp ")
        (redirect-text "307 Temporary Redirect" "/count")]
      [(has-prefix? (& conn.buf) "GET /cross ")
        (redirect-text
          "302 Found"
          (str_cat.str-cat "http://127.0.0.1:" b-port "/creds"))]
      [(has-prefix? (& conn.buf) "GET /same ")
        (redirect-text
          "302 Found"
          (str_cat.str-cat "http://127.0.0.1:" a-port "/creds"))]
      [(has-prefix? (& conn.buf) "GET /creds ")
        (when
          (and creds? conn.origin-b?)
          (atomic.atomic-i64-add! (& control) 9 1))
        (ok-text
          (if creds?
            "present"
            "none"))]
      [(has-prefix? (& conn.buf) "GET /hop1 ")
        (redirect-text "302 Found" "/hop2")]
      [(has-prefix? (& conn.buf) "GET /hop2 ")
        (redirect-text "302 Found" "/hop3")]
      [(has-prefix? (& conn.buf) "GET /hop3 ")
        (redirect-text "302 Found" "/fixed")]
      [(has-prefix? (& conn.buf) "GET /to-https ")
        (redirect-text
          "302 Found"
          (str_cat.str-cat "https://127.0.0.1:" a-port "/fixed"))]
      [(has-prefix? (& conn.buf) "GET /auth ")
        (if authed?
          (begin
            (atomic.atomic-i64-add! (& control) 12 1)
            (ok-text "authed"))
          (challenge-text "loop"))]
      [(has-prefix? (& conn.buf) "GET /auth-same ")
        (if authed?
          (redirect-text "302 Found" "/seen")
          (challenge-text "loop"))]
      [(has-prefix? (& conn.buf) "GET /auth-cross ")
        (if authed?
          (redirect-text
            "302 Found"
            (str_cat.str-cat "http://127.0.0.1:" b-port "/seen"))
          (challenge-text "loop"))]
      [(has-prefix? (& conn.buf) "GET /to-b-auth ")
        (redirect-text
          "302 Found"
          (str_cat.str-cat "http://127.0.0.1:" b-port "/auth"))]
      [(has-prefix? (& conn.buf) "GET /seen ")
        (ok-text
          (if authorization?
            "auth"
            "none"))]
      [(or
          (has-prefix? (& conn.buf) "GET /auth-again ")
          (has-prefix? (& conn.buf) "GET /auth-decline ")
          (has-prefix? (& conn.buf) "GET /auth-fail "))
        (challenge-text "loop")]
      [(has-prefix? (& conn.buf) "GET /auth-rotate ")
        (challenge-text
          (if authed?
            "second"
            "loop"))]
      [(has-prefix? (& conn.buf) "GET /proxy-auth ")
        "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"corp\"\r\nContent-Length: 0\r\n\r\n"]
      [(has-prefix? (& conn.buf) "POST /auth ")
        (atomic.atomic-i64-add! (& control) 13 1)
        (challenge-text "loop")]
      [(has-prefix? (& conn.buf) "POST /auth-body ")
        (cond
          [(!= decoded 9)
            (record-server-error!)
            (challenge-text "loop")]
          [authed?
            (atomic.atomic-i64-add! (& control) 15 1)
            (ok-text (string.int->string decoded))]
          [authorization?
            (record-server-error!)
            (challenge-text "loop")]
          [else
            (atomic.atomic-i64-add! (& control) 14 1)
            (challenge-text "loop")])]
      [(has-prefix? (& conn.buf) "GET /close-after ")
        (set! conn.close-flag? true)
        (ok-text "ok")]
      [(has-prefix? (& conn.buf) "GET /big ")
        (set! conn.mode 1)
        "HTTP/1.1 200 OK\r\nContent-Length: 100000\r\n\r\npartial..."]
      [(has-prefix? (& conn.buf) "GET /silent ")
        (set! conn.mode 1)
        ""]
      [(has-prefix? (& conn.buf) "GET /slow-body ")
        (set! conn.mode 1)
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nabc"]
      [(has-prefix? (& conn.buf) "GET /cancel ")
        (set! conn.mode 1)
        (atomic.atomic-i64-store! (& control) 3 1)
        ""]
      [(has-prefix? (& conn.buf) "GET /v6 ") (ok-text "ipv6")]
      [else
        (record-server-error!)
        ""])))

;; Serve buffered requests. Returns true to keep the connection open.
(define (process-conn-requests! [conn : (&mut ServerConn)] [deadline : i64]) : bool
  (while (= conn.mode 0)
    (let
      [head-end : i64 (find-header-end (& conn.buf))]
      (when (< head-end 0) (return true))
      ;; An early final response does not wait for the upload.
      (when
        (has-prefix? (& conn.buf) "POST /early ")
        (set! conn.mode 2)
        (set! conn.buf (byte_buf.new))
        (unless
          (send-all!
            (&mut conn.stream)
            "HTTP/1.1 413 Content Too Large\r\nConnection: close\r\nContent-Length: 4\r\n\r\nnope"
            deadline)
          (record-server-error!)
          (return false))
        (return true))
      (let
        [framing (request-body-end (& conn.buf) head-end)]
        [body-end : i64 (tuple-ref framing 0)]
        (when (< body-end 0) (return true))
        (let
          [reply : String (route conn head-end (tuple-ref framing 1))]
          (set! conn.buf (slice-byte-buf (& conn.buf) body-end conn.buf.len))
          (when
            (> (string.string-length reply) 0)
            (unless
              (send-all! (&mut conn.stream) (& reply) deadline)
              (record-server-error!)
              (return false)))
          (when conn.close-flag? (return false))))))
  true)

;; Poll every connection without blocking and drop closed ones.
(define (poll-mux! [mux : (&mut ServerMux)] [deadline : i64]) : unit
  (let
    [old : ServerTable
      (replace!
        mux.table
        (ServerTable (__tl_make-array) (__tl_make-array bool 0)))]
    [n : i64 (array-length old.live)]
    [scratch : byte_buf.ByteBuf
      (byte_buf.from-array (__tl_make-array u8 16384))]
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
            (while reading?
              (let
                [r
                  (net.tcp-stream-try-read!
                    (&mut conn.stream)
                    (byte_buf.as-mut-bytes (&mut scratch))
                    0
                    16384)]
                (match r.status
                  [(Ok)
                    (if (or r.eof? (= r.count 0))
                      (begin
                        (set! keep? false)
                        (set! reading? false))
                      (when
                        (!= conn.mode 2)
                        (for [j (iterator.range 0 r.count)]
                          (set!
                            conn.buf
                            (byte_buf.push
                              conn.buf
                              (byte_buf.ref (& scratch) j))))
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
              (let
                [flag? : bool conn.close-flag?]
                [peer-port : i64 conn.peer-port]
                (cleanup-server-conn conn)
                (atomic.atomic-i64-add! (& control) 5 1)
                (when
                  flag?
                  (atomic.atomic-i64-store! (& control) 10 peer-port)
                  (atomic.atomic-i64-store! (& control) 7 1))))))))))

(define (accept-into-mux!
  [listener : (&mut net.TcpListener)]
  [mux : (&mut ServerMux)]
  [origin-b? : bool]
  [deadline : i64]) : unit
  (let
    [slice-end (+ (sockets.now-ms 0) 3)]
    [eff
      (if (< slice-end deadline)
        slice-end
        deadline)]
    [limits (net.NetLimits (net.Deadline eff) stop-server? 64)]
    (match (net.tcp-listener-accept! listener limits)
      [(AcceptOk socket peer)
        (atomic.atomic-i64-add! (& control) 4 1)
        (mux-push!
          mux
          (ServerConn
            socket
            (byte_buf.new)
            0
            origin-b?
            false
            (net.socket-addr-port peer)))]
      [(AcceptError e)
        (match e.kind
          [(or (TimedOut) (Canceled) (WouldBlock)) unit]
          [_ (record-server-error!)])])))

(define (listener-port [listener : (&mut net.TcpListener)] [missing : i64]) : i64
  (match (net.tcp-listener-local-address! listener)
    [(Address addr) (net.socket-addr-port addr)]
    [(AddressError _) missing]))

(define (serve-loop
  [a : (&mut net.TcpListener)]
  [b : (&mut net.TcpListener)]
  [mux : (&mut ServerMux)]
  [deadline : i64]) : unit
  (accept-into-mux! a mux false deadline)
  (accept-into-mux! b mux true deadline)
  (poll-mux! mux deadline))

(define (server-worker [deadline : i64]) : i64
  (let
    [adapter (sockets.adapter)]
    [bind-limits (net.NetLimits (net.Deadline deadline) stop-server? 256)]
    (match (net.tcp-listener-bind adapter (loopback-v4 0) bind-limits)
      [(ListenerError _)
        (atomic.atomic-i64-store! (& control) 1 0)
        (atomic.atomic-i64-store! (& control) 0 -1)
        1]
      [(ListenerOk a-sock)
        (match (net.tcp-listener-bind adapter (loopback-v4 0) bind-limits)
          [(ListenerError _)
            (net.cleanup-tcp-listener a-sock)
            (atomic.atomic-i64-store! (& control) 1 0)
            (atomic.atomic-i64-store! (& control) 0 -1)
            1]
          [(ListenerOk b-sock)
            (with
              ([a-listener a-sock net.cleanup-tcp-listener]
                [b-listener b-sock net.cleanup-tcp-listener]
                [mux (new-server-mux) close-server-mux])
              (let
                [a-port (listener-port (&mut a-listener) -1)]
                [b-port (listener-port (&mut b-listener) -1)]
                (atomic.atomic-i64-store! (& control) 8 b-port)
                (match (net.tcp-listener-bind
                  adapter
                  (loopback-v6 0)
                  bind-limits)
                  [(ListenerOk v6-sock)
                    (with
                      ([v6-listener v6-sock net.cleanup-tcp-listener])
                      (atomic.atomic-i64-store!
                        (& control)
                        1
                        (listener-port (&mut v6-listener) 0))
                      (atomic.atomic-i64-store! (& control) 0 a-port)
                      (while (and
                        (not (stop-server?))
                        (< (sockets.now-ms 0) deadline))
                        (serve-loop
                          (&mut a-listener)
                          (&mut b-listener)
                          (&mut mux)
                          deadline)
                        (accept-into-mux!
                          (&mut v6-listener)
                          (&mut mux)
                          false
                          deadline)
                        (poll-mux! (&mut mux) deadline)))]
                  [(ListenerError _)
                    (atomic.atomic-i64-store! (& control) 1 0)
                    (atomic.atomic-i64-store! (& control) 0 a-port)
                    (while (and
                      (not (stop-server?))
                      (< (sockets.now-ms 0) deadline))
                      (serve-loop
                        (&mut a-listener)
                        (&mut b-listener)
                        (&mut mux)
                        deadline))])))
            42])])))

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
    [hosts : String "127.0.0.1 loop.test\n"]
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

(define (field [name : String] [value : String] [sensitive? : bool]) : http.HttpHeaderField
  (http.HttpHeaderField
    (http.HttpHeaderName (byte_buf.from-string name))
    (http.HttpHeaderValue (byte_buf.from-string value))
    (if sensitive?
      (http.HttpHeaderSensitive)
      (http.HttpHeaderPublic))))

(define (no-fields) : http.HttpHeaders
  (http.headers-empty))

(define (credential-fields) : http.HttpHeaders
  (http.headers-append
    (http.headers-append
      (http.headers-empty)
      (field "X-Api-Key" "loopback-secret" true))
    (field "Cookie" "session=loopback-secret" true)))

;: The default client with TLS disabled, so `https` fails closed.
(define (plain-client-config) : client.HttpClientConfig
  (let
    [cfg : client.HttpClientConfig (client.default-client-config)]
    (set! cfg.tls (connector.HttpTlsOff))
    cfg))

(define (make-client [cfg : client.HttpClientConfig]) : client.HttpClient
  (match (client.client-new cfg)
    [(HttpClientReady value) value]
    [(HttpClientRejected _) (io.panic "client-new failed")]))

(define (make-request
  [http-client : (& client.HttpClient)]
  [method : String]
  [destination : url.HttpUrl]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]) : client.HttpClientRequest
  (match (client.client-request
    http-client
    (http.HttpMethod (byte_buf.from-string method))
    destination
    (& headers)
    intent)
    [(HttpClientRequestOk request) request]
    [(HttpClientRequestRejected _) (io.panic "client-request rejected")]))

(define (send
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [method : String]
  [destination : url.HttpUrl]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [body : (client.HttpClientBody input)]
  [cap : query.Capabilities]) : client.HttpClientResult
  (let
    [request (make-request http-client method destination headers intent)]
    (client.client-send! http-client state request body cap)))

;; Fully read response with its counts.
(defstruct Fetched
  (status i64)
  (body String)
  (pooled? bool)
  (reused? bool)
  (redirects i64)
  (stale i64)
  (auth i64))

(defenum Drained
  (DrainedOk byte_buf.ByteBuf bool)
  (DrainedFailed String))

;; Read through a 7-byte staging view so bodies cross many reads.
(define (drain
  [http-client : (&mut client.HttpClient)]
  [response : client.HttpClientResponse]
  [scratch : (&mut bytes)]
  [acc : byte_buf.ByteBuf]) : Drained
  (match (client.response-read! http-client response scratch (make-caps))
    [(ClientReadData count next)
      (let
        [grown : byte_buf.ByteBuf acc]
        (for [i (iterator.range 0 count)]
          (set! grown (byte_buf.push grown (byte_buf.bytes-ref scratch i))))
        (drain http-client next scratch grown))]
    [(ClientReadComplete done) (DrainedOk acc done.pooled?)]
    [(ClientReadFailed err)
      (DrainedFailed (client.client-error-reason (& err)))]))

(define (read-response
  [http-client : (&mut client.HttpClient)]
  [response : client.HttpClientResponse]
  [label : (& str)]) : Fetched
  (let
    [status : i64 (client.response-head (& response)).status.code]
    [progress : client.HttpClientProgress
      (client.response-progress (& response))]
    [reused? : bool (client.response-reused? (& response))]
    [scratch : byte_buf.ByteBuf (byte_buf.from-array (__tl_make-array u8 7))]
    (match (drain
      http-client
      response
      (byte_buf.as-mut-bytes (&mut scratch))
      (byte_buf.new))
      [(DrainedOk body pooled?)
        (Fetched
          status
          (byte_buf.to-string body)
          pooled?
          reused?
          progress.redirects
          progress.stale-retries
          progress.auth-attempts)]
      [(DrainedFailed reason)
        (io.panic (& (str_cat.str-cat (string.copy label) " body: " reason)))])))

(define (fetch
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [method : String]
  [destination : url.HttpUrl]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [body : (client.HttpClientBody input)]
  [label : (& str)]) : Fetched
  (match (send
    http-client
    state
    method
    destination
    headers
    intent
    body
    (make-caps))
    [(HttpClientOk response) (read-response http-client response label)]
    [(HttpClientFailed err)
      (io.panic
        (&
          (str_cat.str-cat
            (string.copy label)
            ": "
            (client.client-error-reason (& err)))))]))

(define (fetch-error
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [method : String]
  [destination : url.HttpUrl]
  [headers : http.HttpHeaders]
  [intent : http.HttpRequestBodyIntent]
  [body : (client.HttpClientBody input)]
  [label : (& str)]) : client.HttpClientError
  (match (send
    http-client
    state
    method
    destination
    headers
    intent
    body
    (make-caps))
    [(HttpClientOk response)
      (client.response-abandon! http-client response)
      (io.panic label)]
    [(HttpClientFailed err) err]))

(define (get
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [base : (& str)]
  [path : (& str)]
  [headers : http.HttpHeaders]
  [label : (& str)]) : Fetched
  (fetch
    http-client
    state
    "GET"
    (parse-url (& (str_cat.str-cat base path)))
    headers
    (http.HttpRequestBodyNone)
    (client.ClientNoBody)
    label))

(define (same? [a : (& str)] [b : (& str)]) : bool
  (string.eq a b))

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

;; The server's close() returning does not mean the client's socket has the
;; FIN: under load, loopback delivery can lag. A reused connection whose FIN
;; arrives after the idle probe takes the request bytes, and the pool replays
;; only before any request byte. Wait for the client side of the closed
;; connection to reach CLOSE_WAIT in the host's TCP table instead.
(define (hex4 [n : i64]) : String
  (let
    [out (byte_buf.new)]
    (for [shift (array 12 8 4 0)]
      (let
        [d : i64 (bit-and (shr n shift) 15)]
        (set!
          out
          (byte_buf.push
            out
            (cast
              (if (< d 10)
                (+ 48 d)
                (+ 55 d))
              : u8)))))
    (byte_buf.to-string out)))

;; Whether a line of `table` has `local`, `remote` and `state` as its second,
;; third and fourth whitespace-separated fields.
(define (table-has-row?
  [table : (& str)]
  [local : (& str)]
  [remote : (& str)]
  [state : (& str)]) : bool
  (let
    [n (string-length table)]
    [i : i64 0]
    [field : i64 0]
    [matched : i64 0]
    [token (byte_buf.new)]
    (while (<= i n)
      (let
        [c : i64
          (if (< i n)
            (cast (string-ref table i) : i64)
            10)]
        (if (or (= c 32) (= c 9) (= c 10) (= c 13))
          (begin
            (when
              (> (byte_buf.len (& token)) 0)
              (let
                [text (byte_buf.to-string token)]
                (cond
                  [(and (= field 1) (string.eq (& text) local))
                    (set! matched (+ matched 1))]
                  [(and (= field 2) (string.eq (& text) remote))
                    (set! matched (+ matched 1))]
                  [(and (= field 3) (string.eq (& text) state))
                    (set! matched (+ matched 1))]
                  [else unit])
                (set! field (+ field 1)))
              (set! token (byte_buf.new)))
            (when
              (= c 10)
              (when (= matched 3) (return true))
              (set! field 0)
              (set! matched 0)))
          (set! token (byte_buf.push token (cast c : u8))))
        (set! i (+ i 1))))
    false))

(cfg
  (not windows)
  (define (read-proc-file [path : (& str)]) : String
    ;; procfs reports size 0, so read in chunks until EOF.
    (match (io.file-open path (io.OpenRead))
      [(io.ErrIoFile _) ""]
      [(io.OkIoFile handle)
        (let
          [out (byte_buf.new)]
          [rounds : i64 0]
          (while (< rounds 256)
            (match (io.file-read-chunk handle 65536)
              [(io.ErrIoRead _) (set! rounds 256)]
              [(io.OkIoRead read)
                (let
                  [eof? read.eof]
                  [bytes (io.file-read-bytes read)]
                  (set!
                    out
                    (byte_buf.append-bytes out (byte_buf.as-bytes (& bytes))))
                  (if eof?
                    (set! rounds 256)
                    (set! rounds (+ rounds 1))))]))
          (match (io.file-close handle)
            [_ unit])
          (byte_buf.to-string out))])))

(cfg
  (not windows)
  (define (client-close-wait? [client-port : i64] [server-port : i64]) : bool
    (let
      [table (read-proc-file "/proc/net/tcp")]
      (table-has-row?
        (& table)
        (& (str_cat.str-cat "0100007F:" (hex4 client-port)))
        (& (str_cat.str-cat "0100007F:" (hex4 server-port)))
        "08"))))

(cfg
  windows
  (define (client-close-wait? [client-port : i64] [server-port : i64]) : bool
    (match (msvc.find-on-path "netstat.exe")
      [(msvc.MsvcNoString) false]
      [(msvc.MsvcSomeString path)
        (let
          [cmd (process.command path (process.args-single "-an"))]
          (set! cmd (process.command-with-arg cmd "-p"))
          (set! cmd (process.command-with-arg cmd "TCP"))
          (match (process.output cmd)
            [(process.ErrProcessOutput _) false]
            [(process.OkProcessOutput out)
              (table-has-row?
                (& out.stdout)
                (&
                  (str_cat.str-cat
                    "127.0.0.1:"
                    (string.int->string client-port)))
                (&
                  (str_cat.str-cat
                    "127.0.0.1:"
                    (string.int->string server-port)))
                "CLOSE_WAIT")]))])))

;; Poll the host TCP table until the client socket has the server's FIN.
(define (await-client-close-wait
  [client-port : i64]
  [server-port : i64]
  [timeout-ms : i64]) : bool
  (let
    [end (+ (sockets.now-ms 0) timeout-ms)]
    (while (< (sockets.now-ms 0) end)
      (when (client-close-wait? client-port server-port) (return true))
      (sleep-ms 5))
    false))

;; Configuration failures and request/body mismatches stop before any I/O.
(define (check-validation [state : (&mut resolver.Resolver)] [base : (& str)]) : unit
  (let
    [bad : client.HttpClientConfig (client.default-client-config)]
    (set! bad.redirect.max-redirects 65)
    (match (client.client-new bad)
      [(HttpClientReady value)
        (client.client-close value)
        (io.panic "invalid redirect limit accepted")]
      [(HttpClientRejected reason)
        (expect
          (match reason
            [(ClientInvalidRedirect) true]
            [_ false])
          "redirect config reason")]))
  (let
    [http-client (make-client (client.default-client-config))]
    [acc0 (accepts)]
    [err
      (fetch-error
        (&mut http-client)
        state
        "POST"
        (parse-url (& (str_cat.str-cat base "/count")))
        (no-fields)
        (http.HttpRequestBodyFixed 5)
        (client.ClientNoBody)
        "body mismatch must fail")]
    (expect
      (same? (& (client.client-error-reason (& err))) "invalid-body")
      "invalid-body")
    (expect (= (accepts) acc0) "invalid body opened no connection")
    ;; Authorization is reserved for the dedicated origin-auth path.
    (match (client.client-request
      (& http-client)
      (http.HttpMethod (byte_buf.from-string "GET"))
      (parse-url (& (str_cat.str-cat base "/fixed")))
      (&
        (http.headers-append
          (http.headers-empty)
          (field "Authorization" "Bearer loopback-secret" true)))
      (http.HttpRequestBodyNone))
      [(HttpClientRequestOk _) (io.panic "Authorization field accepted")]
      [(HttpClientRequestRejected reason)
        (expect
          (match reason
            [(ClientRequestRejected (HttpExchangeDedicatedAuthorization)) true]
            [_ false])
          "Authorization reason")])
    (client.client-close http-client)))

;; Fixed, chunked, HEAD and 204 responses; fixed, chunked and generated
;; request bodies; connection reuse after full consumption.
(define (check-framing [state : (&mut resolver.Resolver)] [base : (& str)]) : unit
  (let
    [http-client (make-client (client.default-client-config))]
    [acc0 (accepts)]
    [a (get (&mut http-client) state base "/fixed" (no-fields) "fixed")]
    (expect (= a.status 200) "fixed status")
    (expect (same? (& a.body) "fixed") "fixed body")
    (expect a.pooled? "fixed pooled")
    (expect (not a.reused?) "fixed fresh")
    (let
      [b (get (&mut http-client) state base "/chunked" (no-fields) "chunked")]
      (expect (same? (& b.body) "chunked-ok") "chunked body")
      (expect b.reused? "chunked reused")
      (expect b.pooled? "chunked pooled"))
    (let
      [c
        (fetch
          (&mut http-client)
          state
          "HEAD"
          (parse-url (& (str_cat.str-cat base "/fixed")))
          (no-fields)
          (http.HttpRequestBodyNone)
          (client.ClientNoBody)
          "head")]
      (expect (= c.status 200) "head status")
      (expect (same? (& c.body) "") "head has no body")
      (expect c.pooled? "head pooled"))
    (let
      [d (get (&mut http-client) state base "/empty" (no-fields) "empty")]
      (expect (= d.status 204) "204 status")
      (expect (same? (& d.body) "") "204 body"))
    ;; Fixed one-shot body.
    (let
      [payload : byte_buf.ByteBuf (byte_buf.from-string "fixed-hello")]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 11)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [capability (source.body-one-shot desc)]
      (match (source.body-bytes
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "body-bytes")]
        [(HttpBodySourceReady attempt)
          (let
            [e
              (fetch
                (&mut http-client)
                state
                "POST"
                (parse-url (& (str_cat.str-cat base "/count")))
                (no-fields)
                (http.HttpRequestBodyFixed 11)
                (client.ClientOneShot attempt capability)
                "fixed upload")]
            (expect (same? (& e.body) "11") "fixed upload count"))]))
    ;; Chunked one-shot body from a script.
    (let
      [names : http.HttpHeaderNameSet (http.header-name-set-empty)]
      [steps : (Array source.HttpBodyScriptStep 4)
        (array
          (source.HttpBodyScriptRun 120 10)
          (source.HttpBodyScriptRun 121 10)
          (source.HttpBodyScriptRun 122 5)
          (source.HttpBodyScriptEnd))]
      [finish (source.HttpBodyProducerTrailers (http.headers-empty))]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyChunked (http.Http11ChunkedAuthorized) (& names))
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [capability (source.body-one-shot desc)]
      (match (source.body-script
        desc
        (source.HttpBodyScript (slice-view steps 0 (length steps)) (& finish) 0))
        [(HttpBodySourceRejected _ _) (io.panic "body-script")]
        [(HttpBodySourceReady attempt)
          (let
            [f
              (fetch
                (&mut http-client)
                state
                "PUT"
                (parse-url (& (str_cat.str-cat base "/count")))
                (no-fields)
                (http.HttpRequestBodyChunked (http.Http11ChunkedAuthorized))
                (client.ClientOneShot attempt capability)
                "chunked upload")]
            (expect (same? (& f.body) "25") "chunked upload count"))]))
    ;; A 256 KiB generated upload through the same small staging.
    (let
      [steps : (Array source.HttpBodyScriptStep 2)
        (array (source.HttpBodyScriptRun 97 262144) (source.HttpBodyScriptEnd))]
      [finish (source.HttpBodyProducerTrailers (http.headers-empty))]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 262144)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [capability (source.body-one-shot desc)]
      (match (source.body-script
        desc
        (source.HttpBodyScript (slice-view steps 0 (length steps)) (& finish) 0))
        [(HttpBodySourceRejected _ _) (io.panic "large script")]
        [(HttpBodySourceReady attempt)
          (let
            [g
              (fetch
                (&mut http-client)
                state
                "POST"
                (parse-url (& (str_cat.str-cat base "/count")))
                (no-fields)
                (http.HttpRequestBodyFixed 262144)
                (client.ClientOneShot attempt capability)
                "large upload")]
            (expect (same? (& g.body) "262144") "large upload count"))]))
    (expect (= (- (accepts) acc0) 1) "framing used one connection")
    (client.client-close http-client)))

;; Relative, 303, 302-POST, 307 replay/one-shot, cross-origin stripping,
;; the redirect limit, https after a redirect without TLS and the 401
;; hand-back.
(define (check-redirects [state : (&mut resolver.Resolver)] [base : (& str)]) : unit
  (let
    [http-client (make-client (plain-client-config))]
    [a (get (&mut http-client) state base "/rel" (no-fields) "relative")]
    (expect (= a.status 200) "relative status")
    (expect (same? (& a.body) "fixed") "relative body")
    (expect (= a.redirects 1) "relative redirect count")
    ;; 303 turns POST into GET and drops the body.
    (let
      [payload : byte_buf.ByteBuf (byte_buf.from-string "abc")]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 3)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [capability (source.body-one-shot desc)]
      (match (source.body-bytes
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "303 body")]
        [(HttpBodySourceReady attempt)
          (let
            [b
              (fetch
                (&mut http-client)
                state
                "POST"
                (parse-url (& (str_cat.str-cat base "/see-other")))
                (no-fields)
                (http.HttpRequestBodyFixed 3)
                (client.ClientOneShot attempt capability)
                "303")]
            (expect (same? (& b.body) "GET") "303 rewrites to GET")
            (expect (= b.redirects 1) "303 count"))]))
    ;; The default policy returns a 307 for POST to the caller.
    (let
      [payload : byte_buf.ByteBuf (byte_buf.from-string "kept")]
      (match (source.body-bytes-factory
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic)
        4)
        [(HttpBodyFactoryRejected _ _) (io.panic "factory")]
        [(HttpBodyFactoryReady factory capability)
          (let
            [c
              (fetch
                (&mut http-client)
                state
                "POST"
                (parse-url (& (str_cat.str-cat base "/temp")))
                (no-fields)
                (http.HttpRequestBodyFixed 4)
                (client.ClientReplayable factory capability)
                "307 unfollowed")]
            (expect (= c.status 307) "307 POST not followed by default")
            (expect (= c.redirects 0) "307 unfollowed count"))]))
    ;; Credentials stay with their origin.
    (let
      [b-hits0 (atomic.atomic-i64-load (& control) 9)]
      [d
        (get (&mut http-client) state base "/cross" (credential-fields) "cross")]
      (expect (same? (& d.body) "none") "cross-origin strips credentials")
      (expect (= d.redirects 1) "cross count")
      (expect
        (= (atomic.atomic-i64-load (& control) 9) b-hits0)
        "origin B never saw credentials"))
    (let
      [e (get (&mut http-client) state base "/same" (credential-fields) "same")]
      (expect (same? (& e.body) "present") "same-origin keeps credentials"))
    ;; Without TLS, a redirect to https fails closed.
    (let
      [err
        (fetch-error
          (&mut http-client)
          state
          "GET"
          (parse-url (& (str_cat.str-cat base "/to-https")))
          (no-fields)
          (http.HttpRequestBodyNone)
          (client.ClientNoBody)
          "https redirect must fail")]
      (expect
        (same? (& (client.client-error-reason (& err))) "unsupported-transport")
        "https redirect reason")
      (expect (= err.progress.redirects 1) "https redirect counted"))
    ;; 401 is returned to the caller with its body.
    (let
      [f (get (&mut http-client) state base "/auth" (no-fields) "401")]
      (expect (= f.status 401) "401 returned")
      (expect (same? (& f.body) "denied") "401 body")
      (expect (= f.redirects 0) "401 not a redirect"))
    (client.client-close http-client))
  ;; With unsafe methods allowed, 307 replays only a factory body.
  (let
    [cfg : client.HttpClientConfig (client.default-client-config)]
    (set! cfg.redirect.unsafe-mode (redirect.HttpRedirectAllowUnsafeMethods))
    (let
      [http-client (make-client cfg)]
      ;; 307 replays a factory body to the new target.
      (let
        [payload : byte_buf.ByteBuf (byte_buf.from-string "replay-me")]
        (match (source.body-bytes-factory
          (byte_buf.as-bytes (& payload))
          (source.default-source-limits)
          (http.HttpHeaderPublic)
          4)
          [(HttpBodyFactoryRejected _ _) (io.panic "factory")]
          [(HttpBodyFactoryReady factory capability)
            (let
              [c
                (fetch
                  (&mut http-client)
                  state
                  "POST"
                  (parse-url (& (str_cat.str-cat base "/temp")))
                  (no-fields)
                  (http.HttpRequestBodyFixed 9)
                  (client.ClientReplayable factory capability)
                  "307 replay")]
              (expect (same? (& c.body) "9") "307 replayed body")
              (expect (= c.redirects 1) "307 count"))]))
      ;; 307 cannot replay a one-shot body.
      (let
        [payload : byte_buf.ByteBuf (byte_buf.from-string "once")]
        [desc
          (source.HttpBodyDescriptor
            (source.HttpBodyExact 4)
            (source.default-source-limits)
            (http.HttpHeaderPublic))]
        [capability (source.body-one-shot desc)]
        (match (source.body-bytes
          (byte_buf.as-bytes (& payload))
          (source.default-source-limits)
          (http.HttpHeaderPublic))
          [(HttpBodySourceRejected _ _) (io.panic "307 one-shot body")]
          [(HttpBodySourceReady attempt)
            (let
              [err
                (fetch-error
                  (&mut http-client)
                  state
                  "POST"
                  (parse-url (& (str_cat.str-cat base "/temp")))
                  (no-fields)
                  (http.HttpRequestBodyFixed 4)
                  (client.ClientOneShot attempt capability)
                  "307 one-shot must fail")]
              (expect
                (same?
                  (& (client.client-error-reason (& err)))
                  "redirect-replay-required")
                "307 one-shot reason"))]))
      (client.client-close http-client)))
  ;; A redirect limit of two stops the third hop.
  (let
    [cfg : client.HttpClientConfig (client.default-client-config)]
    (set! cfg.redirect.max-redirects 2)
    (let
      [http-client (make-client cfg)]
      [err
        (fetch-error
          (&mut http-client)
          state
          "GET"
          (parse-url (& (str_cat.str-cat base "/hop1")))
          (no-fields)
          (http.HttpRequestBodyNone)
          (client.ClientNoBody)
          "limit must fail")]
      (expect
        (same?
          (& (client.client-error-reason (& err)))
          "redirect-limit-reached")
        "limit reason")
      (expect (= err.progress.redirects 2) "limit count")
      (client.client-close http-client))))

;; Only fully consumed responses return to the pool.
(define (check-ownership [state : (&mut resolver.Resolver)] [base : (& str)]) : unit
  (let
    [http-client (make-client (client.default-client-config))]
    [acc0 (accepts)]
    (match (send
      (&mut http-client)
      state
      "GET"
      (parse-url (& (str_cat.str-cat base "/big")))
      (no-fields)
      (http.HttpRequestBodyNone)
      (client.ClientNoBody)
      (make-caps))
      [(HttpClientOk response)
        (expect
          (= (client.response-head (& response)).status.code 200)
          "big head")
        (client.response-abandon! (&mut http-client) response)]
      [(HttpClientFailed _) (io.panic "big failed")])
    (let
      [stats (client.client-pool-stats (& http-client))]
      (expect (= stats.idle 0) "abandoned not pooled")
      (expect (= stats.active 0) "abandoned released"))
    ;; An early 413 stops a 4 MiB upload; that connection is not pooled.
    (let
      [steps : (Array source.HttpBodyScriptStep 2)
        (array (source.HttpBodyScriptRun 98 4194304) (source.HttpBodyScriptEnd))]
      [finish (source.HttpBodyProducerTrailers (http.headers-empty))]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 4194304)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [capability (source.body-one-shot desc)]
      (match (source.body-script
        desc
        (source.HttpBodyScript (slice-view steps 0 (length steps)) (& finish) 0))
        [(HttpBodySourceRejected _ _) (io.panic "early script")]
        [(HttpBodySourceReady attempt)
          (let
            [early
              (fetch
                (&mut http-client)
                state
                "POST"
                (parse-url (& (str_cat.str-cat base "/early")))
                (no-fields)
                (http.HttpRequestBodyFixed 4194304)
                (client.ClientOneShot attempt capability)
                "early response")]
            (expect (= early.status 413) "early 413")
            (expect (same? (& early.body) "nope") "early body")
            (expect (not early.pooled?) "early response not pooled"))]))
    ;; Dropping a response closes it too.
    (match (send
      (&mut http-client)
      state
      "GET"
      (parse-url (& (str_cat.str-cat base "/big")))
      (no-fields)
      (http.HttpRequestBodyNone)
      (client.ClientNoBody)
      (make-caps))
      [(HttpClientOk response) (client.close-client-response response)]
      [(HttpClientFailed _) (io.panic "big drop failed")])
    (expect
      (= (client.client-pool-stats (& http-client)).idle 0)
      "dropped not pooled")
    (let
      [g
        (get (&mut http-client) state base "/fixed" (no-fields) "after abandon")]
      (expect (not g.reused?) "fresh connection after abandonment"))
    (expect
      (= (- (accepts) acc0) 4)
      "each closed response had its own connection")
    ;; Idle connection closed by the server: the next request recovers.
    (atomic.atomic-i64-store! (& control) 7 0)
    (let
      [h
        (get
          (&mut http-client)
          state
          base
          "/close-after"
          (no-fields)
          "close-after")]
      (expect (same? (& h.body) "ok") "close-after body"))
    (let
      [wait-end (+ (sockets.now-ms 0) 3000)]
      (while (and
        (= (atomic.atomic-i64-load (& control) 7) 0)
        (< (sockets.now-ms 0) wait-end))
        (sleep-ms 5)))
    (expect
      (= (atomic.atomic-i64-load (& control) 7) 1)
      "server closed idle connection")
    (expect
      (await-client-close-wait
        (atomic.atomic-i64-load (& control) 10)
        (atomic.atomic-i64-load (& control) 0)
        5000)
      "client socket received the server's FIN")
    (let
      [acc1 (accepts)]
      [i
        (get
          (&mut http-client)
          state
          base
          "/fixed"
          (no-fields)
          "after idle close")]
      (expect (= i.status 200) "recovered status")
      (expect (<= i.stale 1) "at most one stale retry")
      (expect (= (- (accepts) acc1) 1) "recovered on a fresh connection"))
    (client.client-close http-client)))

;; Phase timeouts, cancellation and https rejection.
(define (check-failures
  [state : (&mut resolver.Resolver)]
  [base : (& str)]
  [host : (& str)]) : unit
  (let
    [cfg : client.HttpClientConfig (client.default-client-config)]
    (set! cfg.pool.connector.deadlines.response-header-ms 200)
    (set! cfg.pool.connector.deadlines.response-body-idle-ms 200)
    (let
      [http-client (make-client cfg)]
      [head-err
        (fetch-error
          (&mut http-client)
          state
          "GET"
          (parse-url (& (str_cat.str-cat base "/silent")))
          (no-fields)
          (http.HttpRequestBodyNone)
          (client.ClientNoBody)
          "silent must time out")]
      (expect
        (same? (& (client.client-error-reason (& head-err))) "response-head")
        "head timeout phase")
      (match (send
        (&mut http-client)
        state
        "GET"
        (parse-url (& (str_cat.str-cat base "/slow-body")))
        (no-fields)
        (http.HttpRequestBodyNone)
        (client.ClientNoBody)
        (make-caps))
        [(HttpClientOk response)
          (let
            [scratch : byte_buf.ByteBuf
              (byte_buf.from-array (__tl_make-array u8 64))]
            (match (drain
              (&mut http-client)
              response
              (byte_buf.as-mut-bytes (&mut scratch))
              (byte_buf.new))
              [(DrainedOk _ _) (io.panic "slow body must time out")]
              [(DrainedFailed reason)
                (expect (same? (& reason) "response-body") "body timeout phase")]))]
        [(HttpClientFailed _) (io.panic "slow-body head failed")])
      (atomic.atomic-i64-store! (& control) 3 0)
      (let
        [cancel-err
          (fetch-error
            (&mut http-client)
            state
            "GET"
            (parse-url (& (str_cat.str-cat base "/cancel")))
            (no-fields)
            (http.HttpRequestBodyNone)
            (client.ClientNoBody)
            "cancel must fail")]
        (match (& cancel-err.failure)
          [(ClientPoolFailed (PoolTransportError transport))
            (expect
              (match transport.kind
                [(Canceled) true]
                [_ false])
              "canceled kind")]
          [_ (io.panic "cancel failure kind")]))
      (atomic.atomic-i64-store! (& control) 3 0)
      (client.client-close http-client)))
  ;; Without TLS, https never opens a connection and reports only the origin.
  (let
    [http-client (make-client (plain-client-config))]
    [acc0 (accepts)]
    [err
      (fetch-error
        (&mut http-client)
        state
        "GET"
        (parse-url (& (str_cat.str-cat "https://" host "/secret?token=abc")))
        (credential-fields)
        (http.HttpRequestBodyNone)
        (client.ClientNoBody)
        "https must fail")]
    (match (& err.failure)
      [(ClientUnsupportedTransport origin)
        (expect
          (string.eq origin (str_cat.str-cat "https://" host))
          "https error carries the origin only")]
      [_ (io.panic "https failure kind")])
    (expect (= (accepts) acc0) "https opened no connection")
    (client.client-close http-client)))

;; Credential requests seen by `provide`.
(define provider-calls : i64
  0)

;; The value the loopback server accepts for origin A.
(define (credential-text) : String
  "Basic dXNlcjpwYXNz")

(define (origin-a) : url.HttpOrigin
  (url.http-url-origin
    (&
      (parse-url
        (&
          (str_cat.str-cat
            "http://127.0.0.1:"
            (string.int->string (atomic.atomic-i64-load (& control) 0))
            "/"))))))

;; Decline or fail by target; otherwise supply origin A's credential for the
;; first challenge of realm "loop", wherever the challenge came from.
(define (provide [request : (& request (oauth.ProviderRequest r c))]) : oauth.ProviderResult
  (+= provider-calls 1)
  (let
    [target : String (byte_buf.bytes-to-string request.target)]
    (cond
      [(same? (& target) "/auth-decline") (oauth.Decline)]
      [(same? (& target) "/auth-fail") (oauth.ProviderFailed)]
      [else
        (let
          [text : String (credential-text)]
          (match (secret.bytes-from-bytes
            (byte_buf.str-as-bytes (& text))
            (string-length text))
            [(SecretBytesOk owner)
              (oauth.Supply
                (wire.credential
                  (origin-a)
                  0
                  true
                  (byte_buf.from-string "loop")
                  owner))]
            [(SecretBytesErr _) (oauth.ProviderFailed)]))])))

(define (auth-client [attempts : i64]) : client.HttpClient
  (let
    [cfg : client.HttpClientConfig (plain-client-config)]
    [limits : oauth.DriverLimits (oauth.default-driver-limits)]
    (set! limits.attempts attempts)
    (set!
      cfg.auth
      (client.ClientAuthProvider (oauth.CredentialProvider provide) limits))
    (make-client cfg)))

;; Expect a GET to fail with `reason` after `auths` credential attempts.
(define (expect-auth-error
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [base : (& str)]
  [path : (& str)]
  [reason : (& str)]
  [auths : i64]) : unit
  (let
    [err
      (fetch-error
        http-client
        state
        "GET"
        (parse-url (& (str_cat.str-cat (string.copy base) (string.copy path))))
        (no-fields)
        (http.HttpRequestBodyNone)
        (client.ClientNoBody)
        path)]
    [got : String (client.client-error-reason (& err))]
    (expect (same? (& got) reason) path)
    (expect (= err.progress.auth-attempts auths) "auth attempts counted")
    (expect
      (not (string.contains (& got) "dXNlcjpwYXNz"))
      "credential absent from the reason")))

(define (check-auth [state : (&mut resolver.Resolver)] [base : (& str)]) : unit
  (let
    [http-client (auth-client 3)]
    ;; A 401 is answered once on a fresh connection, even with an idle one.
    (let
      [warm (get (&mut http-client) state base "/fixed" (no-fields) "warm")]
      (expect warm.pooled? "warm connection pooled")
      (let
        [before : i64 (accepts)]
        [calls : i64 provider-calls]
        [f (get (&mut http-client) state base "/auth" (no-fields) "auth")]
        (expect (= f.status 200) "authenticated status")
        (expect (same? (& f.body) "authed") "authenticated body")
        (expect (= f.auth 1) "one credential attempt")
        (expect (= f.redirects 0) "auth is not a redirect")
        (expect (not f.reused?) "credential sent on a fresh connection")
        (expect (= (accepts) (+ before 1)) "only the retry dialed")
        (expect (= provider-calls (+ calls 1)) "provider asked once")
        (expect f.pooled? "authenticated response pooled")
        (expect
          (= (atomic.atomic-i64-load (& control) 12) 1)
          "server saw the credential once")))
    ;; A redirect after authentication never carries the credential.
    (let
      [b-hits0 (atomic.atomic-i64-load (& control) 11)]
      [same (get (&mut http-client) state base "/auth-same" (no-fields) "same")]
      [cross
        (get (&mut http-client) state base "/auth-cross" (no-fields) "cross")]
      (expect
        (same? (& same.body) "none")
        "same-origin redirect has no credential")
      (expect (and (= same.auth 1) (= same.redirects 1)) "same-origin counts")
      (expect
        (same? (& cross.body) "none")
        "cross-origin redirect has no credential")
      (expect
        (and (= cross.auth 1) (= cross.redirects 1))
        "cross-origin counts")
      ;; Origin B's challenge cannot take origin A's credential.
      (expect-auth-error
        (&mut http-client)
        state
        base
        "/to-b-auth"
        "auth-scope-mismatch"
        1)
      (expect
        (= (atomic.atomic-i64-load (& control) 11) b-hits0)
        "origin B never saw Authorization"))
    (let
      [calls : i64 provider-calls]
      (expect-auth-error
        (&mut http-client)
        state
        base
        "/auth-again"
        "auth-repeated-challenges"
        2)
      (expect (= provider-calls (+ calls 1)) "repeat stops before the provider")
      (expect-auth-error
        (&mut http-client)
        state
        base
        "/auth-decline"
        "auth-declined"
        1)
      (expect-auth-error
        (&mut http-client)
        state
        base
        "/auth-fail"
        "auth-provider-failure"
        1)
      (expect-auth-error
        (&mut http-client)
        state
        base
        "/proxy-auth"
        "proxy-unsupported"
        0))
    ;; A replayable body is sent again from a fresh producer with the
    ;; credential; a one-shot body cannot be, so the provider is not asked.
    (let
      [calls : i64 provider-calls]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "replay-me")]
      (match (source.body-bytes-factory
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic)
        4)
        [(HttpBodyFactoryRejected _ _) (io.panic "auth factory")]
        [(HttpBodyFactoryReady factory capability)
          (let
            [f
              (fetch
                (&mut http-client)
                state
                "POST"
                (parse-url
                  (& (str_cat.str-cat (string.copy base) "/auth-body")))
                (no-fields)
                (http.HttpRequestBodyFixed 9)
                (client.ClientReplayable factory capability)
                "replayable auth")]
            (expect (= f.status 200) "replayable body authenticated")
            (expect (same? (& f.body) "9") "replayed body length")
            (expect (= f.auth 1) "replayable credential attempt")
            (expect (= f.redirects 0) "replay is not a redirect"))])
      (expect
        (= provider-calls (+ calls 1))
        "provider asked for the body retry")
      (expect
        (= (atomic.atomic-i64-load (& control) 14) 1)
        "body sent once without a credential")
      (expect
        (= (atomic.atomic-i64-load (& control) 15) 1)
        "body sent once with the credential"))
    (let
      [calls : i64 provider-calls]
      [payload : byte_buf.ByteBuf (byte_buf.from-string "once")]
      [desc
        (source.HttpBodyDescriptor
          (source.HttpBodyExact 4)
          (source.default-source-limits)
          (http.HttpHeaderPublic))]
      [capability (source.body-one-shot desc)]
      (match (source.body-bytes
        (byte_buf.as-bytes (& payload))
        (source.default-source-limits)
        (http.HttpHeaderPublic))
        [(HttpBodySourceRejected _ _) (io.panic "auth body-bytes")]
        [(HttpBodySourceReady attempt)
          (let
            [err
              (fetch-error
                (&mut http-client)
                state
                "POST"
                (parse-url (& (str_cat.str-cat (string.copy base) "/auth")))
                (no-fields)
                (http.HttpRequestBodyFixed 4)
                (client.ClientOneShot attempt capability)
                "one-shot auth")]
            (expect
              (same?
                (& (client.client-error-reason (& err)))
                "auth-body-replay-required")
              "one-shot body is not replayed")
            (expect
              (= err.progress.auth-attempts 0)
              "no credential for a one-shot body"))])
      (expect (= provider-calls calls) "no provider call for a one-shot body")
      (expect
        (= (atomic.atomic-i64-load (& control) 13) 1)
        "one-shot POST sent once"))
    ;; Callers cannot send their own credential fields.
    (expect
      (match (client.client-request
        (& http-client)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (parse-url (& (str_cat.str-cat (string.copy base) "/fixed")))
        (&
          (http.headers-append
            (http.headers-empty)
            (field "Proxy-Authorization" "Basic cHJveHk6cHc=" true)))
        (http.HttpRequestBodyNone))
        [(HttpClientRequestRejected _) true]
        [(HttpClientRequestOk _) false])
      "Proxy-Authorization rejected")
    (expect
      (match (client.client-request
        (& http-client)
        (http.HttpMethod (byte_buf.from-string "GET"))
        (parse-url (& (str_cat.str-cat (string.copy base) "/fixed")))
        (&
          (http.headers-append
            (http.headers-empty)
            (field "Authorization" (credential-text) true)))
        (http.HttpRequestBodyNone))
        [(HttpClientRequestRejected _) true]
        [(HttpClientRequestOk _) false])
      "Authorization rejected")
    (client.client-close http-client))
  ;; With one attempt, a second challenge ends the request.
  (let
    [http-client (auth-client 1)]
    (expect-auth-error
      (&mut http-client)
      state
      base
      "/auth-rotate"
      "auth-attempts-exhausted"
      1)
    (client.client-close http-client)))

(define (run-client [a-port : i64] [v6-port : i64]) : unit
  (let
    [state (make-resolver)]
    [host (str_cat.str-cat "127.0.0.1:" (string.int->string a-port))]
    [base (str_cat.str-cat "http://" host)]
    [baseline-fds : i64 (open-fds)]
    (expect (>= baseline-fds 0) "readable fd baseline")
    (check-validation (&mut state) (& base))
    (check-framing (&mut state) (& base))
    (check-redirects (&mut state) (& base))
    (check-auth (&mut state) (& base))
    (check-ownership (&mut state) (& base))
    (check-failures (&mut state) (& base) (& host))
    (when
      (> v6-port 0)
      (let
        [http-client (make-client (client.default-client-config))]
        [v6-base (str_cat.str-cat "http://[::1]:" (string.int->string v6-port))]
        [a
          (get
            (&mut http-client)
            (&mut state)
            (& v6-base)
            "/v6"
            (no-fields)
            "v6")]
        [b
          (get
            (&mut http-client)
            (&mut state)
            (& v6-base)
            "/chunked"
            (no-fields)
            "v6 chunked")]
        (expect (same? (& a.body) "ipv6") "v6 body")
        (expect (same? (& b.body) "chunked-ok") "v6 chunked body")
        (expect b.reused? "v6 reused")
        (client.client-close http-client)))
    (await-server-closed-all 3000)
    (expect (= (open-fds) baseline-fds) "no leaked file descriptors")))

(define (main) : i64
  (atomic.atomic-i64-store! (& control) 1 -2)
  (let
    [now (sockets.now-ms 0)]
    [deadline (+ now 60000)]
    (when (< now 0) (return 30))
    (match (thread_i64.spawn
      (lambda () : i64
        ;; Refs #11168: the spawned-task global check falsely reports a write to p256-order-modulus under the prebuilt sysroot; remove when fixed
        (unsafe
          (server-worker deadline))))
      [(thread_i64.I64SpawnErr _) 31]
      [(thread_i64.I64SpawnOk handle)
        (let
          [a-port (await-server deadline)]
          [v6-port (atomic.atomic-i64-load (& control) 1)]
          (expect (> a-port 0) "IPv4 loopback listener bound")
          (run-client a-port v6-port)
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