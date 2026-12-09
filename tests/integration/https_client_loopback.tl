;# Verified HTTPS through the public stdlib.net.http_client against
;# loopback-only OpenSSL servers: pooled TLS reuse and origin isolation,
;# close_notify on client close, certificate rejection at the TLS-handshake
;# phase, a truncated body that is never pooled, a close-delimited body ended
;# by close_notify, the handshake deadline, an https->http redirect, a 401
;# answered with a credential written over a fresh TLS stream, IPv6 when
;# available, and the secret-free pool identity keys. Every wait polls a peer
;# log line or a socket under a bounded deadline. Only the keep-alive peer
;# reads its responses from stdin, which s_server does not handle when piped
;# on Windows, so that scenario runs on other hosts only.
(import stdlib.atomic)
(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(cfg windows (import stdlib.msvc))
(import stdlib.net)
(import stdlib.net.http_auth_wire as wire)
(import stdlib.net.http_client as client)
(import stdlib.net.http_connector as connector)
(import stdlib.net.http_origin_auth as oauth)
(import stdlib.net.http_types as http)
(import stdlib.net.ip)
(cfg windows (import stdlib.net_windows as host))
(cfg (not windows) (import stdlib.net_linux as host))
(import stdlib.net.resolver)
(import stdlib.net.resolver_config as config)
(import stdlib.net.resolver_policy as policy)
(import stdlib.net.resolver_query as query)
(import stdlib.net.url)
(import stdlib.process)
(import stdlib.profile as allocs)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)
(import stdlib.time)

(include-str root "stdlib/tests/fixtures/tls_client/root.pem.in")
(include-str other-root "stdlib/tests/fixtures/tls_client/ec-root.pem.in")

;: Server flags the TLS 1.3 client supports.
(define tls13 : String
  "-tls1_3 -groups P-256 -ciphersuites TLS_AES_128_GCM_SHA256 -sigalgs rsa_pss_rsae_sha256")

(define (note [message : (& str)]) : unit
  (io.stderr-write-line (buf.str-as-bytes message)))

;: Report `message` and return `code`, so the caller still stops its peer.
(define (fail [code : i64] [message : (& str)]) : i64
  (note message)
  code)

(define (pause) : unit
  (match (time.sleep-ms 10)
    [_ unit]))

(define (never) : bool
  false)

(define next-dns-id : i64
  4096)

(define (entropy) : query.QueryId
  (+= next-dns-id 1)
  (query.FreshId (cast next-dns-id : u16)))

(define (caps) : query.Capabilities
  (query.Capabilities (host.adapter) entropy never))

;: `wrong.test` reaches the loopback server but is not in its certificate.
(define (make-resolver) : resolver.Resolver
  (let
    [servers
      (array
        (config.Nameserver (ip.V4 (ip.ipv4 127 0 0 1)) (cast 5353 : u16) 0))]
    [suffixes (array "test.")]
    [hosts : String "127.0.0.1 wrong.test\n"]
    (match (resolver.open
      (config.from-explicit
        (& servers)
        (& suffixes)
        (buf.str-as-bytes (& hosts))
        1000)
      0)
      [(Opened state) state]
      [(OpenFailed _) (io.panic "resolver open failed")])))

(define (parse-url [text : (& str)]) : url.HttpUrl
  (match (url.parse-http-url text (url.default-url-limits))
    [(HttpUrlOk u) u]
    [(HttpUrlErr _) (io.panic "parse-url failed")]))

(define (profile [pem : (& str)] [handshake-ms : i64]) : connector.HttpTlsProfile
  (match (connector.tls-profile-pem (buf.str-as-bytes pem))
    [(HttpTlsProfileOk value)
      (connector.tls-profile-with-handshake-ms value handshake-ms)]
    [(HttpTlsProfileErr _) (io.panic "fixture anchors rejected")]))

;: A client trusting exactly `pem` over the given address family.
(define (make-client
  [pem : (& str)]
  [handshake-ms : i64]
  [family : policy.FamilyPolicy]) : client.HttpClient
  (let
    [cfg : client.HttpClientConfig (client.default-client-config)]
    (set! cfg.tls (connector.HttpTlsVerified (profile pem handshake-ms)))
    (set! cfg.pool.connector.family family)
    (match (client.client-new cfg)
      [(HttpClientReady value) value]
      [(HttpClientRejected _) (io.panic "client-new failed")])))

(define (send
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [target : (& str)]) : client.HttpClientResult
  (match (client.client-request
    http-client
    (http.HttpMethod (buf.from-string "GET"))
    (parse-url target)
    (& (http.headers-empty))
    (http.HttpRequestBodyNone))
    [(HttpClientRequestOk request)
      (client.client-send!
        http-client
        state
        request
        (client.ClientNoBody)
        (caps))]
    [(HttpClientRequestRejected _) (io.panic "client-request rejected")]))

;; A fully read response.
(defstruct Response
  (status i64)
  (body String)
  (pooled? bool)
  (reused? bool))

(defenum Fetch
  (Fetched Response)
  (FetchFailed client.HttpClientError))

;; Read through a 5-byte staging view so bodies cross several reads.
(define (drain
  [http-client : (&mut client.HttpClient)]
  [response : client.HttpClientResponse]
  [scratch : (&mut bytes)]
  [acc : buf.ByteBuf]
  [status : i64]
  [reused? : bool]) : Fetch
  (match (client.response-read! http-client response scratch (caps))
    [(ClientReadData count next)
      (let
        [grown : buf.ByteBuf acc]
        (for [i (iterator.range 0 count)]
          (set! grown (buf.push grown (buf.bytes-ref scratch i))))
        (drain http-client next scratch grown status reused?))]
    [(ClientReadComplete done)
      (Fetched (Response status (buf.to-string acc) done.pooled? reused?))]
    [(ClientReadFailed err) (FetchFailed err)]))

(define (read-all
  [http-client : (&mut client.HttpClient)]
  [response : client.HttpClientResponse]) : Fetch
  (let
    [status : i64 (client.response-head (& response)).status.code]
    [reused? : bool (client.response-reused? (& response))]
    [scratch : buf.ByteBuf (buf.from-array (__tl_make-array u8 5))]
    (drain
      http-client
      response
      (buf.as-mut-bytes (&mut scratch))
      (buf.new)
      status
      reused?)))

(define (fetch
  [http-client : (&mut client.HttpClient)]
  [state : (&mut resolver.Resolver)]
  [target : (& str)]) : Fetch
  (match (send http-client state target)
    [(HttpClientOk response) (read-all http-client response)]
    [(HttpClientFailed err) (FetchFailed err)]))

;: Whether `fetch` returned `status` and exactly `body`, pooled as given.
(define (fetched?
  [result : (& Fetch)]
  [body : (& str)]
  [pooled? : bool]
  [reused? : bool]) : bool
  (match result
    [(Fetched f)
      (and
        (= f.status 200)
        (string.eq f.body body)
        (= f.pooled? pooled?)
        (= f.reused? reused?))]
    [(FetchFailed err)
      (note
        (& (str_cat.str-cat "fetch failed: " (client.client-error-reason err))))
      false]))

;: Whether `result` failed in `phase` with `kind` for `origin` and `safety`,
;: with nothing but the canonical origin as text, after closing its socket.
(define (failed-with?
  [result : Fetch]
  [phase : connector.HttpTransportPhase]
  [kind : connector.HttpTransportErrorKind]
  [origin : (& str)]
  [safety : connector.HttpTransportRetrySafety]) : bool
  (match result
    [(Fetched _) false]
    [(FetchFailed err)
      (match err.failure
        [(ClientPoolFailed failure)
          (match failure
            [(PoolTransportError transport)
              (and
                (= transport.phase phase)
                (= transport.kind kind)
                (= transport.retry-safety safety)
                (string.eq transport.origin origin)
                (= transport.disposition (connector.HttpDispositionClosed)))]
            [_ false])]
        [_ false])]))

;; Peer processes.
(define (read-port [log : (& str)] [prefix : (& str)]) : i64
  (let
    [start : i64 0]
    (while (not (string.is-string-prefix-at log prefix start))
      (when (>= start (string-length log)) (return 0))
      (set! start (+ start 1)))
    (let
      [port : i64 0]
      [i (+ start (string-length prefix))]
      (while (< i (string-length log))
        (let
          [ch (cast (string-ref log i) : i64)]
          (when (or (= ch 13) (= ch 10)) (return port))
          (unless (and (>= ch 48) (<= ch 57)) (return 0))
          (set! port (+ (* 10 port) (- ch 48)))
          (when (> port 65535) (return 0)))
        (set! i (+ i 1)))
      0)))

(define (log-has? [file : (& str)] [needle : (& str)]) : bool
  (with-arena
    scratch
    (let
      [log (buf.to-string (io.read-file-or file (buf.new)))]
      (string.contains (& log) needle))))

;: Poll the peer log for `needle` until `ms` milliseconds have passed.
(define (await-log [file : (& str)] [needle : (& str)] [ms : i64]) : bool
  (let
    [deadline (+ (host.now-ms 0) ms)]
    (while (< (host.now-ms 0) deadline)
      (when (log-has? file needle) (return true))
      (pause))
    false))

(define (await-port [file : (& str)] [prefix : (& str)] [ms : i64]) : i64
  (let
    [deadline (+ (host.now-ms 0) ms)]
    (while (< (host.now-ms 0) deadline)
      (let
        [port
          (with-arena
            scratch
            (let
              [log (buf.to-string (io.read-file-or file (buf.new)))]
              (read-port (& log) prefix)))]
        (when (> port 0) (return port)))
      (pause))
    0))

;: Answer the n-th `GET` line logged by the server with the file `r<n>` of
;: the peer directory, and only after that request has arrived.
(define relay : String
  "dir=$1; sent=0; while :; do n=$(grep -c '^GET ' \"$dir/peer.log\" 2>/dev/null); if [ \"${n:-0}\" -gt \"$sent\" ]; then sent=$((sent + 1)); [ -f \"$dir/r$sent\" ] || break; cat \"$dir/r$sent\"; fi; sleep 0.02; done | ")

;: Start `server` with its output in `<dir>/peer.log` and run `scenario` on
;: the port it reports after `prefix`. A peer that never listens returns 0
;: from `skip` when given, else 22.
(define (run-peer
  [server : (& str)]
  [dir : (& str)]
  [prefix : (& str)]
  [skip-code : i64]
  [scenario : (-> i64 String (&mut process.ProcessChild) i64)]) : i64
  (let
    [log (string.append dir "/peer.log")]
    [script : String
      (str_cat.str-cat
        (string.copy server)
        " -cert stdlib/tests/fixtures/tls_client/server.pem.in -key stdlib/tests/fixtures/tls_client/server.key.in > \"$1/peer.log\" 2>&1")]
    ;; CreateProcessA receives an explicit application name and does not search PATH.
    [shell : String
      (cfg
        windows
        (match (msvc.find-on-path "sh.exe")
          [(msvc.MsvcSomeString path) path]
          [(msvc.MsvcNoString)
            (note "sh.exe missing from PATH")
            (return 21)])
        "/bin/sh")]
    [cmd (process.command shell (process.args-single "-c"))]
    (set! cmd (process.command-with-arg cmd script))
    (set! cmd (process.command-with-arg cmd "https-peer"))
    (set! cmd (process.command-with-arg cmd (string.copy dir)))
    ;; A stale log from the previous peer must not supply its port.
    (let
      [_ (fs.remove-file-status (& log))]
      unit)
    (match (process.start-contained cmd)
      [(process.ErrProcessChild error)
        (note (& (process.error-message error)))
        21]
      [(process.OkProcessChild child)
        (with
          ([peer child process.cleanup-process-child])
          (let
            [port (await-port (& log) prefix 15000)]
            [result
              (if (= port 0)
                skip-code
                (scenario port (string.copy dir) (&mut peer)))]
            [_ (process.terminate-and-wait (&mut peer))]
            ;; Only the optional IPv6 peer (skip code 0) may stay silent when it
            ;; never listens; an IPv4 peer that never listens (openssl missing
            ;; or a rejected flag) is a failure and reports its log.
            (when
              (and (!= result 42) (not (and (= port 0) (= skip-code 0))))
              (when
                (= port 0)
                (note "https peer never reported a listening port"))
              (let
                [e (io.read-file-or (& log) (buf.new))]
                (when (> (buf.len (& e)) 0) (note (& (buf.to-string e))))))
            result))])))

(define (write-response [dir : (& str)] [index : i64] [text : (& str)]) : unit
  (io.write-file
    (& (str_cat.str-cat (string.copy dir) "/r" (string.int->string index)))
    (buf.str-as-bytes text)))

(define (clear-responses [dir : (& str)]) : unit
  (for [index (iterator.range 1 5)]
    (let
      [_
        (fs.remove-file-status
          (&
            (str_cat.str-cat (string.copy dir) "/r" (string.int->string index))))]
      unit)))

(define (fixed [body : (& str)]) : String
  (str_cat.str-cat
    "HTTP/1.1 200 OK\r\nContent-Length: "
    (string.int->string (string-length body))
    "\r\n\r\n"
    (string.copy body)))

;: The URL of `file` in the scratch directory `dir`. On Windows `dir`
;: joins its parts with `\`, which a URL path may not hold.
(define (file-url [port : i64] [dir : (& str)] [file : (& str)]) : String
  (let
    [path (buf.new)]
    (for [i (iterator.range 0 (string-length dir))]
      (let
        [ch (cast (string-ref dir i) : i64)]
        (set!
          path
          (buf.push
            path
            (cast
              (if (= ch 92)
                47
                ch)
              : u8)))))
    (str_cat.str-cat
      (origin "localhost" port)
      "/"
      (buf.to-string path)
      "/"
      (string.copy file))))

;: Write `text` as a file that `openssl s_server -HTTP` sends as the whole
;: response. On Windows s_server reads the file in text mode, which turns
;: CRLF into LF, so each CR is doubled there to read back as `\r\n`.
(define (write-served [path : (& str)] [text : (& str)]) : unit
  (let
    [out (buf.new)]
    (for [i (iterator.range 0 (string-length text))]
      (let
        [ch (cast (string-ref text i) : u8)]
        (cfg windows (when (= ch 13) (set! out (buf.push out ch))) unit)
        (set! out (buf.push out ch))))
    (io.write-file path (buf.as-bytes (& out)))))

(define (origin [host-name : (& str)] [port : i64]) : String
  (str_cat.str-cat
    "https://"
    (string.copy host-name)
    ":"
    (string.int->string port)))

;; Scenarios.
;: One connection serves three requests. A different origin on the same
;: server is not offered the pooled TLS stream: its own handshake times out
;: while the server is busy, and the pooled stream is still reused after.
(define (reuse-steps [http-client : (&mut client.HttpClient)] [port : i64]) : i64
  (let
    [state (make-resolver)]
    [base (origin "localhost" port)]
    [other (origin "127.0.0.1" port)]
    (unless
      (fetched?
        (& (fetch http-client (&mut state) (& (string.append base "/one"))))
        "one"
        true
        false)
      (return (fail 101 "first https GET")))
    (unless
      (fetched?
        (& (fetch http-client (&mut state) (& (string.append base "/two"))))
        "two"
        true
        true)
      (return (fail 102 "pooled TLS stream reused")))
    (unless
      (failed-with?
        (fetch http-client (&mut state) (& (string.append other "/x")))
        (connector.HttpPhaseTlsHandshake)
        (connector.TimedOut)
        (& other)
        (connector.HttpRetryBeforeRequestBytes))
      (return (fail 103 "other origin dials its own TLS stream")))
    (unless
      (fetched?
        (& (fetch http-client (&mut state) (& (string.append base "/three"))))
        "three"
        true
        true)
      (return (fail 104 "pooled stream survives another origin")))
    (let
      [stats (client.client-pool-stats http-client)]
      (unless
        (and (= stats.reuses 2) (= stats.idle 1))
        (return (fail 105 "pool counts"))))
    42))

;: Pooled reuse and isolation, then closing the client sends close_notify.
(define (keep-alive
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [http-client (make-client (& root) 1500 (policy.OnlyV4))]
    [log (string.append dir "/peer.log")]
    [r (reuse-steps (&mut http-client) port)]
    (client.client-close http-client)
    (cond
      [(!= r 42) r]
      [(not (await-log (& log) "DONE" 10000)) (fail 106 "close_notify")]
      [(log-has? (& log) "unexpected eof") (fail 107 "abortive close")]
      [else 42])))

;: A host name outside the certificate and an untrusted root both fail in
;: the TLS-handshake phase, are safe to retry and close the socket.
(define (rejections
  [port : i64]
  [_dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [state (make-resolver)]
    [trusting (make-client (& root) 5000 (policy.OnlyV4))]
    [untrusting (make-client (& other-root) 5000 (policy.OnlyV4))]
    [wrong (origin "wrong.test" port)]
    [base (origin "localhost" port)]
    [mismatch
      (fetch (&mut trusting) (&mut state) (& (string.append wrong "/")))]
    [untrusted
      (fetch (&mut untrusting) (&mut state) (& (string.append base "/")))]
    (client.client-close trusting)
    (client.client-close untrusting)
    (match (& mismatch)
      [(FetchFailed err)
        (unless
          (string.eq (client.client-error-reason err) "tls-handshake")
          (return (fail 113 "tls-handshake reason")))]
      [(Fetched _) (return (fail 116 "mismatch fetched"))])
    (unless
      (failed-with?
        mismatch
        (connector.HttpPhaseTlsHandshake)
        (connector.TlsIdentityMismatch)
        (& wrong)
        (connector.HttpRetryBeforeRequestBytes))
      (return (fail 111 "hostname mismatch")))
    (unless
      (failed-with?
        untrusted
        (connector.HttpPhaseTlsHandshake)
        (connector.TlsUntrusted)
        (& base)
        (connector.HttpRetryBeforeRequestBytes))
      (return (fail 112 "untrusted root")))
    42))

;; Slot 0: the truncating relay's port (0 while starting, -1 on failure).
(define relay-control : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

(define (relay-limits [ms : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline (+ (host.now-ms 0) ms)) never 8192))

;; Read what `from` has buffered into `chunk`: the byte count, 0 when nothing
;; is waiting, or -1 on EOF or a transport error.
(define (read-some [from : (&mut net.TcpStream)] [chunk : (&mut buf.ByteBuf)]) : i64
  (let
    [capacity (buf.len chunk)]
    [r (net.tcp-stream-try-read! from (buf.as-mut-bytes chunk) 0 capacity)]
    (match r.status
      [(net.Err error)
        (match error.kind
          [(or (net.WouldBlock) (net.Interrupted)) 0]
          [_ -1])]
      [(net.Ok)
        (if (and r.eof? (= r.count 0))
          -1
          r.count)])))

;; Write `count` bytes of `data` from `start`, or return false.
(define (write-all
  [to : (&mut net.TcpStream)]
  [data : (& bytes)]
  [start : i64]
  [count : i64]) : bool
  (let
    [offset : i64 0]
    (while (< offset count)
      (let
        [w
          (net.tcp-stream-write!
            to
            data
            (+ start offset)
            (- count offset)
            (relay-limits 5000))]
        (match w.status
          [(net.Err _) (return false)]
          [(net.Ok) (set! offset (+ offset w.count))])))
    true))

;; Relay plain TCP between `client` and `server`. Server records pass whole,
;; up to the first 19-byte application-data record: under the pinned
;; TLS_AES_128_GCM_SHA256 suite only an encrypted alert (2 bytes, content
;; type, 16-byte tag) has that length, as every handshake message has a
;; 4-byte header. That close_notify is forwarded when `forward-alert?`, else
;; dropped, and the client side then ends with a graceful FIN: a clean close
;; or a truncated stream on every host. Killing the peer instead would reset
;; the connection on Windows.
(define (relay-records
  [client : (&mut net.TcpStream)]
  [server : (&mut net.TcpStream)]
  [forward-alert? : bool]) : i64
  (let
    [chunk (buf.from-array (__tl_make-array u8 16384))]
    [pending (buf.new)]
    [deadline (+ (host.now-ms 0) 15000)]
    (while (< (host.now-ms 0) deadline)
      (let
        [up (read-some client (&mut chunk))]
        (when
          (and (> up 0) (not (write-all server (buf.as-bytes (& chunk)) 0 up)))
          (return 64))
        (let
          [down (read-some server (&mut chunk))]
          (when
            (> down 0)
            (set!
              pending
              (buf.append-bytes-range pending (buf.as-bytes (& chunk)) 0 down)))
          (let
            [more? : bool true]
            (while (and more? (>= (buf.len (& pending)) 5))
              (let
                [length : i64
                  (+
                    (* 256 (cast (buf.ref (& pending) 3) : i64))
                    (cast (buf.ref (& pending) 4) : i64))]
                [total : i64 (+ 5 length)]
                [held : i64 (buf.len (& pending))]
                (cond
                  [(< held total) (set! more? false)]
                  [(and
                    (= (cast (buf.ref (& pending) 0) : i64) 23)
                    (= length 19))
                    (when
                      (and
                        forward-alert?
                        (not
                          (write-all client (buf.as-bytes (& pending)) 0 total)))
                      (return 65))
                    (let
                      [_ (net.tcp-stream-shutdown! client (net.ShutdownWrite))]
                      [_ (net.tcp-stream-close! client)]
                      (return 42))]
                  [else
                    (unless
                      (write-all client (buf.as-bytes (& pending)) 0 total)
                      (return 65))
                    (let
                      [rest
                        (buf.append-bytes-range
                          (buf.new)
                          (buf.as-bytes (& pending))
                          total
                          (- held total))]
                      (set! pending rest))]))))
          (cond
            [(< up 0) (return 66)]
            [(< down 0) (return 67)]
            [(and (= up 0) (= down 0))
              (match (time.sleep-ms 1)
                [_ unit])]
            [else unit]))))
    68))

;; The relay thread: listen on an ephemeral loopback port published in
;; `relay-control`, then accept `clients` clients in turn and relay each to
;; the peer on `peer-port`.
(define (truncating-relay
  [peer-port : i64]
  [clients : i64]
  [forward-alert? : bool]) : i64
  (match (net.tcp-listener-bind
    (host.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
    (relay-limits 5000))
    [(net.ListenerError _)
      (atomic.atomic-i64-store! (& relay-control) 0 -1)
      61]
    [(net.ListenerOk bound)
      (with
        ([listener bound net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut listener))
          [(net.AddressError _)
            (atomic.atomic-i64-store! (& relay-control) 0 -1)
            61]
          [(net.Address address)
            (atomic.atomic-i64-store!
              (& relay-control)
              0
              (net.socket-addr-port address))
            (let
              [served : i64 0]
              (while (< served clients)
                (let
                  [r : i64 (relay-one (&mut listener) peer-port forward-alert?)]
                  (unless (= r 42) (return r))
                  (set! served (+ served 1))))
              42)]))]))

;; Accept one client on `listener` and relay it to the peer on `peer-port`.
(define (relay-one
  [listener : (&mut net.TcpListener)]
  [peer-port : i64]
  [forward-alert? : bool]) : i64
  (match (net.tcp-listener-accept! listener (relay-limits 10000))
    [(net.AcceptError _) 62]
    [(net.AcceptOk accepted _)
      (with
        ([client accepted net.cleanup-tcp-stream])
        (match (net.tcp-stream-connect
          (host.adapter)
          (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) peer-port))
          (relay-limits 5000))
          [(net.StreamError _) 63]
          [(net.StreamOk dialed)
            (with
              ([server dialed net.cleanup-tcp-stream])
              (relay-records (&mut client) (&mut server) forward-alert?))]))]))

;; Wait for the relay to publish its port: the port, or 0.
(define (await-relay-port [ms : i64]) : i64
  (let
    [deadline (+ (host.now-ms 0) ms)]
    (while (< (host.now-ms 0) deadline)
      (let
        [port (atomic.atomic-i64-load (& relay-control) 0)]
        (when (!= port 0) (return port)))
      (match (time.sleep-ms 1)
        [_ unit]))
    0))

;: The response declares 64 body bytes and the peer sends 7, then
;: close_notify, which an in-process relay drops before ending the stream
;: with a FIN: the TLS stream ends without close_notify, the body is
;: incomplete and nothing is pooled.
(define (truncated
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (atomic.atomic-i64-store! (& relay-control) 0 0)
  (match (thread_i64.spawn
    (lambda () : i64
      ;; Refs #11168: the spawned-task global check falsely reports a write to p256-order-modulus under the prebuilt sysroot; remove when fixed
      (unsafe
        (truncating-relay port 1 false))))
    [(thread_i64.I64SpawnErr _) (fail 127 "relay spawn")]
    [(thread_i64.I64SpawnOk worker)
      (let
        [relay-port (await-relay-port 5000)]
        [state (make-resolver)]
        [http-client (make-client (& root) 5000 (policy.OnlyV4))]
        [result : i64
          (if (<= relay-port 0)
            128
            (match (send
              (&mut http-client)
              (&mut state)
              (& (file-url relay-port (& dir) "truncated.txt")))
              [(HttpClientFailed _) 121]
              [(HttpClientOk response)
                (match (read-all (&mut http-client) response)
                  [(Fetched _) 122]
                  [(FetchFailed err)
                    (match err.failure
                      [(ClientPoolFailed failure)
                        (match failure
                          [(PoolProtocolError transport _)
                            (if (and
                              (=
                                transport.phase
                                (connector.HttpPhaseResponseBody))
                              (= transport.kind (connector.TlsTruncated))
                              (=
                                transport.retry-safety
                                (connector.HttpRetryNotSafe)))
                              42
                              123)]
                          [_ 124])]
                      [_ 125])])]))]
        [stats (client.client-pool-stats (& http-client))]
        (client.client-close http-client)
        (let
          [relayed : i64
            (match (thread_i64.join worker)
              [(thread_i64.I64JoinOk value) value]
              [(thread_i64.I64JoinErr _) 69])]
          (cond
            [(!= relayed 42) (fail relayed "truncating relay")]
            [(!= result 42) (fail result "truncated body")]
            [(or (!= stats.idle 0) (!= stats.active 0))
              (fail 126 "truncated stream pooled")]
            [else 42])))]))

;; The client socket that has the server's FIN is in CLOSE_WAIT in the host
;; TCP table, so the idle probe can see the close; poll for that instead of
;; sleeping.
(define (hex4 [n : i64]) : String
  (let
    [out (buf.new)]
    (for [shift (array 12 8 4 0)]
      (let
        [d : i64 (bit-and (shr n shift) 15)]
        (set!
          out
          (buf.push
            out
            (cast
              (if (< d 10)
                (+ 48 d)
                (+ 55 d))
              : u8)))))
    (buf.to-string out)))

;; Whether a line of `table` has `remote` and `state` as its third and fourth
;; whitespace-separated fields.
(define (table-has-peer? [table : (& str)] [remote : (& str)] [state : (& str)]) : bool
  (let
    [n (string-length table)]
    [i : i64 0]
    [field : i64 0]
    [matched : i64 0]
    [token (buf.new)]
    (while (<= i n)
      (let
        [c : i64
          (if (< i n)
            (cast (string-ref table i) : i64)
            10)]
        (if (or (= c 32) (= c 9) (= c 10) (= c 13))
          (begin
            (when
              (> (buf.len (& token)) 0)
              (let
                [text (buf.to-string token)]
                (cond
                  [(and (= field 2) (string.eq (& text) remote))
                    (set! matched (+ matched 1))]
                  [(and (= field 3) (string.eq (& text) state))
                    (set! matched (+ matched 1))]
                  [else unit])
                (set! field (+ field 1)))
              (set! token (buf.new)))
            (when
              (= c 10)
              (when (= matched 2) (return true))
              (set! field 0)
              (set! matched 0)))
          (set! token (buf.push token (cast c : u8))))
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
          [out (buf.new)]
          [rounds : i64 0]
          (while (< rounds 256)
            (match (io.file-read-chunk handle 65536)
              [(io.ErrIoRead _) (set! rounds 256)]
              [(io.OkIoRead read)
                (let
                  [eof? read.eof]
                  [bytes (io.file-read-bytes read)]
                  (set! out (buf.append-bytes out (buf.as-bytes (& bytes))))
                  (if eof?
                    (set! rounds 256)
                    (set! rounds (+ rounds 1))))]))
          (match (io.file-close handle)
            [_ unit])
          (buf.to-string out))])))

(cfg
  (not windows)
  (define (close-wait? [remote-port : i64]) : bool
    (let
      [table (read-proc-file "/proc/net/tcp")]
      (table-has-peer?
        (& table)
        (& (str_cat.str-cat "0100007F:" (hex4 remote-port)))
        "08"))))

(cfg
  windows
  (define (close-wait? [remote-port : i64]) : bool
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
              (table-has-peer?
                (& out.stdout)
                (&
                  (str_cat.str-cat
                    "127.0.0.1:"
                    (string.int->string remote-port)))
                "CLOSE_WAIT")]))])))

;; Poll until a client socket connected to 127.0.0.1:`remote-port` has the
;; server's FIN, for at most `ms`.
(define (await-close-wait [remote-port : i64] [ms : i64]) : bool
  (let
    [deadline (+ (host.now-ms 0) ms)]
    (while (< (host.now-ms 0) deadline)
      (when (close-wait? remote-port) (return true))
      (match (time.sleep-ms 5)
        [_ unit]))
    false))

;: A server that closes an idle pooled TLS connection is seen by the idle
;: probe: once the client socket has the close, the next request dials a
;: fresh connection instead of reusing the dead one, and the pool counts an
;: eviction.
(define (idle-close-steps
  [http-client : (&mut client.HttpClient)]
  [url : (& str)]
  [remote-port : i64]) : i64
  (let
    [state (make-resolver)]
    (unless
      (fetched? (& (fetch http-client (&mut state) url)) "keep" true false)
      (return (fail 141 "first GET before the idle close")))
    (unless
      (await-close-wait remote-port 5000)
      (return (fail 142 "client socket received the server close")))
    (let
      [before (client.client-pool-stats http-client)]
      (unless
        (fetched? (& (fetch http-client (&mut state) url)) "keep" true false)
        (return (fail 143 "fresh connection after the idle close")))
      (let
        [after (client.client-pool-stats http-client)]
        (unless
          (> after.evictions before.evictions)
          (return (fail 144 "idle close evicted the pooled stream")))))
    42))

;: Through the relay, the peer's close_notify (when `forward-alert?`) and
;: then a FIN close each connection after its response, while it idles in
;: the pool. `s_server -HTTP` itself keeps TCP open after its close_notify.
(define (idle-close-via-relay
  [port : i64]
  [dir : String]
  [forward-alert? : bool]) : i64
  (atomic.atomic-i64-store! (& relay-control) 0 0)
  (match (thread_i64.spawn
    (lambda () : i64
      ;; Refs #11168: the spawned-task global check falsely reports a write to p256-order-modulus under the prebuilt sysroot; remove when fixed
      (unsafe
        (truncating-relay port 2 forward-alert?))))
    [(thread_i64.I64SpawnErr _) (fail 145 "relay spawn")]
    [(thread_i64.I64SpawnOk worker)
      (let
        [relay-port (await-relay-port 5000)]
        [http-client (make-client (& root) 5000 (policy.OnlyV4))]
        [r : i64
          (if (<= relay-port 0)
            146
            (idle-close-steps
              (&mut http-client)
              (& (file-url relay-port (& dir) "keep.txt"))
              relay-port))]
        (client.client-close http-client)
        (let
          [relayed : i64
            (match (thread_i64.join worker)
              [(thread_i64.I64JoinOk value) value]
              [(thread_i64.I64JoinErr _) 69])]
          (cond
            [(!= r 42) r]
            [(!= relayed 42) (fail relayed "idle-close relay")]
            [else 42])))]))

;: An idle connection closed with close_notify and FIN.
(define (idle-close-notify
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (idle-close-via-relay port dir true))

;: An idle connection closed with a bare FIN (no close_notify).
(define (idle-close-fin
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (idle-close-via-relay port dir false))

;; Refused dials per protocol in the trust-cache check.
(define trust-cache-dials : i64
  6)

;; Allocated bytes of `trust-cache-dials` refused GETs to `url`.
(define (dial-bytes [http-client : (&mut client.HttpClient)] [url : (& str)]) : i64
  (let
    [state (make-resolver)]
    [start (allocs.alloc-total)]
    (for [_ (iterator.range 0 trust-cache-dials)]
      (match (fetch http-client (&mut state) url)
        [_ unit]))
    (- (allocs.alloc-total) start)))

;: The pool builds its TLS configuration once: after the first https dial,
;: more refused https dials allocate about what refused http dials do,
;: rather than re-parsing the trust source each time.
(define (trust-cache) : i64
  (let
    [http-client (make-client (& root) 5000 (policy.OnlyV4))]
    [warm (dial-bytes (&mut http-client) "https://localhost:1/warm")]
    [secure (dial-bytes (&mut http-client) "https://localhost:1/x")]
    [plain (dial-bytes (&mut http-client) "http://localhost:1/x")]
    (client.client-close http-client)
    (cond
      [(<= warm 0) (fail 151 "allocation counters unavailable")]
      ;; Re-parsing even this one-certificate PEM costs about 5 KiB a dial;
      ;; with the pool's cached configuration the difference is a few hundred
      ;; bytes of longer origin keys.
      [(> secure (+ plain (* trust-cache-dials 1024)))
        (fail 152 "https dials re-parse the trust source")]
      [else 42])))

;: A close-delimited body completes at close_notify and is never pooled.
(define (close-delimited
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [state (make-resolver)]
    [http-client (make-client (& root) 5000 (policy.OnlyV4))]
    [result
      (fetch
        (&mut http-client)
        (&mut state)
        (& (file-url port (& dir) "body.txt")))]
    [stats (client.client-pool-stats (& http-client))]
    (client.client-close http-client)
    (cond
      [(not (fetched? (& result) "close-delimited body" false false))
        (fail 131 "close-delimited body")]
      [(!= stats.idle 0) (fail 132 "close-delimited stream pooled")]
      [else 42])))

;: An https response redirecting to http is rejected as a downgrade.
(define (downgrade
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [state (make-resolver)]
    [http-client (make-client (& root) 5000 (policy.OnlyV4))]
    [result : i64
      (match (send
        (&mut http-client)
        (&mut state)
        (& (file-url port (& dir) "redirect.txt")))
        [(HttpClientOk response)
          (client.response-abandon! (&mut http-client) response)
          141]
        [(HttpClientFailed err)
          (if (string.eq
            (client.client-error-reason (& err))
            "redirect-downgrade")
            42
            142)])]
    (client.client-close http-client)
    (if (= result 42)
      42
      (fail result "https->http redirect"))))

;; The origin whose credential `provide-tls` supplies, and its call count.
(define tls-auth-origin : String
  "")
(define tls-provider-calls : i64
  0)

(define (provide-tls [_request : (& request (oauth.ProviderRequest r c))]) : oauth.ProviderResult
  (+= tls-provider-calls 1)
  (let
    [text : String "Basic dGxzOnB3"]
    (match (secret.bytes-from-bytes
      (buf.str-as-bytes (& text))
      (string-length text))
      [(SecretBytesOk owner)
        (oauth.Supply
          (wire.credential
            (url.http-url-origin (& (parse-url (& tls-auth-origin))))
            0
            true
            (buf.from-string "tls")
            owner))]
      [(SecretBytesErr _) (oauth.ProviderFailed)])))

;: A 401 over TLS is answered on a fresh verified TLS stream. `-HTTP` serves
;: the challenge file on both connections, so after one credential attempt
;: the repeated challenge ends the request.
(define (tls-auth
  [port : i64]
  [dir : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [state (make-resolver)]
    [cfg : client.HttpClientConfig (client.default-client-config)]
    (set! cfg.tls (connector.HttpTlsVerified (profile (& root) 5000)))
    (set! cfg.pool.connector.family (policy.OnlyV4))
    (set!
      cfg.auth
      (client.ClientAuthProvider
        (oauth.CredentialProvider provide-tls)
        (oauth.default-driver-limits)))
    (set! tls-auth-origin (string.append (origin "localhost" port) "/"))
    (set! tls-provider-calls 0)
    (let
      [http-client
        (match (client.client-new cfg)
          [(HttpClientReady value) value]
          [(HttpClientRejected _) (io.panic "client-new failed")])]
      [result : i64
        (match (send
          (&mut http-client)
          (&mut state)
          (&
            (str_cat.str-cat (origin "localhost" port) "/" dir "/challenge.txt")))
          [(HttpClientOk response)
            (client.response-abandon! (&mut http-client) response)
            161]
          [(HttpClientFailed err)
            (cond
              [(not
                  (string.eq
                    (client.client-error-reason (& err))
                    "auth-repeated-challenges"))
                162]
              [(!= err.progress.auth-attempts 2) 163]
              [(!= tls-provider-calls 1) 164]
              [else 42])])]
      (client.client-close http-client)
      (if (= result 42)
        42
        (fail result "401 over TLS")))))

;: Verified HTTPS over IPv6 loopback to `localhost`.
(define (ipv6 [port : i64] [dir : String] [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [state (make-resolver)]
    [http-client (make-client (& root) 5000 (policy.OnlyV6))]
    [result
      (fetch
        (&mut http-client)
        (&mut state)
        (& (file-url port (& dir) "body.txt")))]
    (client.client-close http-client)
    (if (fetched? (& result) "close-delimited body" false false)
      42
      (fail 151 "IPv6 response"))))

;: A connected peer that never answers fails at the TLS-handshake deadline.
(define (silent) : i64
  (match (net.tcp-listener-bind
    (host.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
    (net.default-limits))
    [(net.ListenerError _) 161]
    [(net.ListenerOk bound)
      (with
        ([listener bound net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut listener))
          [(net.AddressError _) 162]
          [(net.Address address)
            (let
              [state (make-resolver)]
              [http-client (make-client (& root) 300 (policy.OnlyV4))]
              [base (origin "127.0.0.1" (net.socket-addr-port address))]
              [started (host.now-ms 0)]
              [result
                (fetch
                  (&mut http-client)
                  (&mut state)
                  (& (string.append base "/")))]
              [elapsed (- (host.now-ms 0) started)]
              (client.client-close http-client)
              (cond
                [(> elapsed 5000) (fail 164 "handshake deadline too late")]
                [(not
                    (failed-with?
                      result
                      (connector.HttpPhaseTlsHandshake)
                      (connector.TimedOut)
                      (& base)
                      (connector.HttpRetryBeforeRequestBytes)))
                  (fail 163 "handshake deadline")]
                [else 42]))]))]))

;: Pool identity keys separate plain and TLS, trust sources, validation
;: times and reference identities, and carry no secret material.
(define (identities) : i64
  (let
    [https-host (parse-url "https://localhost:8443/a?token=secret")]
    [https-ip (parse-url "https://127.0.0.1:8443/")]
    [plain (parse-url "http://localhost:8443/")]
    [o-host (url.http-url-origin (& https-host))]
    [o-ip (url.http-url-origin (& https-ip))]
    [o-plain (url.http-url-origin (& plain))]
    [a (connector.HttpTlsVerified (profile (& root) 5000))]
    [a2 (connector.HttpTlsVerified (profile (& root) 900))]
    [b (connector.HttpTlsVerified (profile (& other-root) 5000))]
    [fixed
      (connector.HttpTlsVerified
        (connector.tls-profile-with-validation-time
          (profile (& root) 5000)
          1767225600000))]
    [off (connector.HttpTlsOff)]
    [key-a (connector.transport-identity (& o-host) (& a))]
    [key-a2 (connector.transport-identity (& o-host) (& a2))]
    [key-b (connector.transport-identity (& o-host) (& b))]
    [key-fixed (connector.transport-identity (& o-host) (& fixed))]
    [key-ip (connector.transport-identity (& o-ip) (& a))]
    [key-plain (connector.transport-identity (& o-plain) (& a))]
    [key-off (connector.transport-identity (& o-host) (& off))]
    [policy-a (connector.transport-identity-policy-key (& key-a))]
    (cond
      [(not (connector.transport-identity-eq? (& key-a) (& key-a2)))
        (fail 171 "handshake deadline is not identity")]
      [(connector.transport-identity-eq? (& key-a) (& key-b))
        (fail 172 "trust sources share a key")]
      [(connector.transport-identity-eq? (& key-a) (& key-fixed))
        (fail 173 "validation times share a key")]
      [(connector.transport-identity-eq? (& key-a) (& key-ip))
        (fail 174 "reference identities share a key")]
      [(not
          (string.eq
            (connector.transport-identity-policy-key (& key-plain))
            "plain-tcp"))
        (fail 175 "http stays plain under TLS")]
      [(not
          (string.eq
            (connector.transport-identity-policy-key (& key-off))
            "unsupported"))
        (fail 176 "https without TLS")]
      [(not
          (and
            (string.is-string-prefix-at
              (& policy-a)
              "tls13-verified;trust=pem-sha256:"
              0)
            (string.contains
              (& policy-a)
              ";time=system;ref=dns:localhost;alpn=http/1.1")
            (not (string.contains (& policy-a) "secret"))))
        (fail 177 (& policy-a))]
      [(not
          (string.contains
            (& (connector.transport-identity-policy-key (& key-fixed)))
            ";time=fixed:1767225600000;"))
        (fail 178 "fixed validation time key")]
      [(not
          (string.contains
            (& (connector.transport-identity-policy-key (& key-ip)))
            ";ref=ip:127.0.0.1;"))
        (fail 179 "IP reference identity key")]
      [else
        (match (connector.tls-profile-pem
          (buf.str-as-bytes "not a certificate"))
          [(HttpTlsProfileOk _) (fail 180 "invalid anchors accepted")]
          [(HttpTlsProfileErr _) 42])])))

(define (scenarios [dir : (& str)]) : i64
  (let
    [v4 "ACCEPT 127.0.0.1:"]
    [r (identities)]
    (unless (= r 42) (return r))
    (set! r (trust-cache))
    (unless (= r 42) (return r))
    ;; Keeping a connection open across requests needs s_server's stdin,
    ;; which it does not handle when piped on Windows (see
    ;; tls_stream_loopback): pooled TLS reuse and close_notify on client close
    ;; run on other hosts only. The skip prints nothing: the native corpus
    ;; expects empty stderr from a passing test on every host.
    (cfg
      windows
      unit
      (begin
        (write-response dir 1 (& (fixed "one")))
        (write-response dir 2 (& (fixed "two")))
        (write-response dir 3 (& (fixed "three")))
        (set!
          r
          (run-peer
            (&
              (str_cat.str-cat
                relay
                "openssl s_server -naccept 1 -accept 127.0.0.1:0 "
                tls13))
            dir
            v4
            22
            keep-alive))
        (clear-responses dir)
        (unless (= r 42) (return r))))
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 2 -www -accept 127.0.0.1:0 "
            tls13))
        dir
        v4
        22
        rejections))
    (unless (= r 42) (return r))
    (write-served
      (& (string.append dir "/truncated.txt"))
      "HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\npartial")
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 1 -HTTP -accept 127.0.0.1:0 "
            tls13))
        dir
        v4
        22
        truncated))
    (let
      [_ (fs.remove-file-status (& (string.append dir "/truncated.txt")))]
      unit)
    (unless (= r 42) (return r))
    ;; `-HTTP` serves one keep-alive response per connection, then
    ;; close_notify and FIN: the pooled stream is closed while idle.
    (write-served
      (& (string.append dir "/keep.txt"))
      "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nkeep")
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 2 -HTTP -accept 127.0.0.1:0 "
            tls13))
        dir
        v4
        22
        idle-close-notify))
    (when
      (= r 42)
      (set!
        r
        (run-peer
          (&
            (str_cat.str-cat
              "exec openssl s_server -naccept 2 -HTTP -accept 127.0.0.1:0 "
              tls13))
          dir
          v4
          22
          idle-close-fin)))
    (let
      [_ (fs.remove-file-status (& (string.append dir "/keep.txt")))]
      unit)
    (unless (= r 42) (return r))
    ;; `-HTTP` sends the file as the whole response, then close_notify.
    (write-served
      (& (string.append dir "/body.txt"))
      "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nclose-delimited body")
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 1 -HTTP -accept 127.0.0.1:0 "
            tls13))
        dir
        v4
        22
        close-delimited))
    (unless (= r 42) (return r))
    (write-served
      (& (string.append dir "/redirect.txt"))
      "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:9/plain\r\nContent-Length: 0\r\n\r\n")
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 1 -HTTP -accept 127.0.0.1:0 "
            tls13))
        dir
        v4
        22
        downgrade))
    (let
      [_ (fs.remove-file-status (& (string.append dir "/redirect.txt")))]
      unit)
    (unless (= r 42) (return r))
    (io.write-file
      (& (string.append dir "/challenge.txt"))
      (buf.str-as-bytes
        "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"tls\"\r\nContent-Length: 0\r\n\r\n"))
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 2 -HTTP -accept 127.0.0.1:0 "
            tls13))
        dir
        v4
        22
        tls-auth))
    (let
      [_ (fs.remove-file-status (& (string.append dir "/challenge.txt")))]
      unit)
    (unless (= r 42) (return r))
    (set! r (silent))
    (unless (= r 42) (return r))
    ;; IPv6 loopback is optional on the host; without it the peer never listens.
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 1 -HTTP -accept [::1]:0 "
            tls13))
        dir
        "ACCEPT [::1]:"
        0
        ipv6))
    (let
      [_ (fs.remove-file-status (& (string.append dir "/body.txt")))]
      unit)
    ;; Without IPv6 loopback the scenario is skipped silently, since a passing
    ;; test must leave stderr empty.
    (cond [(= r 0) 42] [else r])))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target/exp" "https-client")
    [(io.ErrIoString _) 91]
    [(io.OkIoString directory)
      (let
        [result (scenarios (& directory))]
        [_ (fs.remove-file-status (& (string.append directory "/peer.log")))]
        [_ (fs.remove-dir-status (& directory))]
        result)]))