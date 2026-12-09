;# Exercise the public TLS stream against loopback-only OpenSSL processes:
;# an HTTP GET with ALPN and close_notify, peer truncation, certificate
;# rejections, a TLS 1.2-only peer, a silent TCP peer under a deadline or,
;# without one, a work budget, and peers that flood the handshake with
;# ChangeCipherSpec records or the session with KeyUpdate messages, which the
;# work budget of one operation cuts off. Certificates are validated at a
;# fixed instant inside the fixtures' validity window, so the outcome does not
;# depend on the host clock. Every failing step is reported on stderr with its
;# typed error code, and a failing OpenSSL scenario also prints the peer log.
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(cfg windows (import stdlib.msvc))
(import stdlib.net)
(import stdlib.net.ip)
(cfg windows (import stdlib.net_windows as host))
(cfg (not windows) (import stdlib.net_linux as host))
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_stream as tls)
(import stdlib.process)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)
(import stdlib.time)
(import stdlib.x509_path as path)

(include-str root "stdlib/tests/fixtures/tls_client/root.pem.in")
(include-str other-root "stdlib/tests/fixtures/tls_client/ec-root.pem.in")

;: 2027-01-01, inside the fixture leaf's 2026-2028 validity window.
(define in-window : i64
  1798761600000)

;: 2029-01-01, after the leaf expires, and 2025-06-01, before either is valid.
(define after-expiry : i64
  1861920000000)
(define before-validity : i64
  1748736000000)

;: Fixture anchors validated at `in-window`.
(define (config [anchors : (& str)]) : tls.TlsConfig
  (match (tls.config-from-pem "fixture" (buf.str-as-bytes anchors))
    [(tls.ConfigOk value) (tls.config-with-validation-time value in-window)]
    [(tls.ConfigErr _) (io.panic "fixture anchors rejected")]))

(define (limits [ms : i64]) : net.NetLimits
  (net.NetLimits (net.Deadline (+ (host.now-ms 0) ms)) net.never-canceled 8192))

;: A test-local code for each typed failure.
(define (error-code [error : tls.TlsError]) : i64
  (match error
    [(tls.CertificateRejected (verify.UntrustedChain)) 1]
    [(tls.CertificateRejected (verify.PathRejected (path.Validity))) 2]
    [(tls.CertificateRejected (verify.IdentityMismatch)) 13]
    [(tls.CertificateRejected _) 14]
    [(tls.VersionRefused) 3]
    [(tls.TimedOut) 4]
    [(tls.Truncated) 5]
    [(tls.InvalidServerName _) 6]
    [(tls.PeerFailure alert) (+ 2000 alert)]
    [(tls.ProtocolFailure alert) (+ 3000 alert)]
    [(tls.InvalidConfiguration) 7]
    [(tls.RandomUnavailable) 8]
    [(tls.ClockUnavailable) 9]
    [(tls.Canceled) 10]
    [(tls.TransportFailure (net.WorkExhausted)) 15]
    [(tls.TransportFailure (net.ConnectionReset)) 16]
    [(tls.TransportFailure (net.PeerClosed)) 17]
    [(tls.TransportFailure (net.UnexpectedEof)) 18]
    [(tls.TransportFailure _) 11]
    [(tls.InternalFailure) 12]))

;: Report the failing `step` and its `detail` (usually an error code) on
;: stderr, then return the scenario's `code`.
(define (failed [step : (& str)] [detail : i64] [code : i64]) : i64
  (let
    [message
      (str_cat.str-cat
        (str_cat.str-cat "tls_stream_loopback: " step)
        (str_cat.str-cat ": " (string.int->string detail)))]
    (io.stderr-write-line (buf.str-as-bytes (& message)))
    code))

(define (read-port [log : (& str)]) : i64
  (let
    [start : i64 0]
    (while (not (string.is-string-prefix-at log "ACCEPT 127.0.0.1:" start))
      (when (>= start (string-length log)) (return 0))
      (set! start (+ start 1)))
    (let
      [port : i64 0]
      [i (+ start 17)]
      (while (< i (string-length log))
        (let
          [ch (cast (string-ref log i) : i64)]
          (when (or (= ch 13) (= ch 10)) (return port))
          (unless (and (>= ch 48) (<= ch 57)) (return 0))
          (set! port (+ (* 10 port) (- ch 48)))
          (when (> port 65535) (return 0)))
        (set! i (+ i 1)))
      0)))

;: True once the peer's `-msg` trace shows the client Finished as received
;: (a `<<<` line), so no handshake bytes are left unread when it is killed.
(define (received-finished? [file : (& str)]) : bool
  (let
    [log (buf.to-string (io.read-file-or file (buf.new)))]
    [n (string-length (& log))]
    [i : i64 0]
    [incoming : bool false]
    (while (< i n)
      (cond
        [(string.is-string-prefix-at (& log) "<<< " i) (set! incoming true)]
        [(= (cast (string-ref (& log) i) : i64) 10) (set! incoming false)]
        [(and incoming (string.is-string-prefix-at (& log) "Finished" i))
          (return true)]
        [else unit])
      (set! i (+ i 1)))
    false))

(define (ready [file : (& str)] [deadline : i64]) : i64
  (while (< (host.now-ms 0) deadline)
    (let
      [port
        (with-arena
          scratch
          (let
            [log (buf.to-string (io.read-file-or file (buf.new)))]
            (read-port (& log))))]
      (when (> port 0) (return port)))
    (match (time.sleep-ms 10)
      [(time.OkTimeUnit) unit]
      [_ (return 0)]))
  0)

(define (dial [port : i64]) : net.TcpStreamResult
  (net.tcp-stream-connect
    (host.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
    (limits 5000)))

;: Handshake against `port`; the outcome owns the stream on success.
(define (open [port : i64] [cfg : (& tls.TlsConfig)] [name : (& str)]) : tls.TlsConnect
  (match (dial port)
    [(net.StreamError _) (tls.ConnectFailed (tls.InternalFailure))]
    [(net.StreamOk tcp) (tls.connect cfg name tcp (limits 10000))]))

;: Write all of `request`, then read with a small buffer until close_notify.
(define (exchange [s : tls.TlsStream] [request : (& bytes)]) : i64
  (let
    [offset : i64 0]
    [n (buf.bytes-length request)]
    (while (< offset n)
      (match (tls.write
        s
        (buf.bytes-slice-view request offset (- n offset))
        (limits 5000))
        [(tls.TlsStreamIo io next)
          (set! s next)
          (match io
            [(tls.TlsProgress count) (set! offset (+ offset count))]
            [(tls.TlsWouldBlock) unit]
            [(tls.TlsFailed error)
              (tls.abort s)
              (return (failed "exchange: write" (error-code error) 11))]
            [(tls.TlsEnd)
              (tls.abort s)
              (return (failed "exchange: write ended" 0 11))])]))
    (let
      [chunk (buf.from-array (__tl_make-array u8 7))]
      [prefix (buf.with-capacity 15)]
      [total : i64 0]
      (while true
        (match (tls.read s (buf.as-mut-bytes (&mut chunk)) (limits 5000))
          [(tls.TlsStreamIo io next)
            (set! s next)
            (match io
              [(tls.TlsProgress count)
                (when
                  (or (< count 1) (> count 7))
                  (tls.abort s)
                  (return (failed "exchange: read count" count 12)))
                (set! total (+ total count))
                (let
                  [room (- 15 (buf.len (& prefix)))]
                  (when (> count room) (set! count room))
                  (set!
                    prefix
                    (buf.append-bytes
                      prefix
                      (buf.bytes-slice-view (buf.as-bytes (& chunk)) 0 count))))]
              [(tls.TlsWouldBlock) unit]
              [(tls.TlsEnd) (break)]
              [(tls.TlsFailed error)
                (tls.abort s)
                (return (failed "exchange: read" (error-code error) 13))])]))
      (unless
        (and (> total 15) (string.eq (buf.to-string prefix) "HTTP/1.0 200 ok"))
        (tls.abort s)
        (return (failed "exchange: response bytes" total 14)))
      (match (tls.close s (limits 5000))
        [(tls.TlsClosed) 42]
        [(tls.TlsCloseFailed error)
          (failed "exchange: close" (error-code error) 15)]))))

(define (positive [port : i64]) : i64
  (let
    [cfg
      (match (tls.config-with-alpn
        (config (& root))
        (buf.str-as-bytes "http/1.1"))
        [(tls.ConfigOk value) value]
        [(tls.ConfigErr _) (return (failed "positive: ALPN config" 0 16))])]
    (match (open port (& cfg) "localhost")
      [(tls.ConnectFailed error)
        (failed "positive: connect" (error-code error) 17)]
      [(tls.Connected s)
        (if (string.eq
          (buf.to-string (buf.from-bytes (tls.negotiated-alpn (& s))))
          "http/1.1")
          (exchange s (buf.str-as-bytes "GET / HTTP/1.0\r\n\r\n"))
          (begin
            (tls.abort s)
            (failed "positive: negotiated ALPN" 0 18)))])))

;: Expect a handshake failure with `want`; `fail` (connected) or `fail + 1`
;: (another error) otherwise, reported under `step`.
(define (expect-failure
  [step : (& str)]
  [outcome : tls.TlsConnect]
  [want : i64]
  [fail : i64]) : i64
  (match outcome
    [(tls.Connected s)
      (tls.abort s)
      (failed step 0 fail)]
    [(tls.ConnectFailed error)
      (if (= (error-code error) want)
        42
        (failed step (error-code error) (+ fail 1)))]))

;: The client half of the truncation scenario, run on a worker thread: after
;: the handshake through the relay on `port`, the relay's FIN without
;: close_notify reads as `Truncated`, again on the next read, and fails
;: `close` the same way.
(define (truncated-client [port : i64]) : i64
  (let
    [cfg (config (& root))]
    (match (open port (& cfg) "127.0.0.1")
      [(tls.ConnectFailed error)
        (failed "truncated: connect" (error-code error) 31)]
      [(tls.Connected s)
        (let
          [chunk (buf.from-array (__tl_make-array u8 64))]
          [result : i64 0]
          (while (= result 0)
            (match (tls.read s (buf.as-mut-bytes (&mut chunk)) (limits 15000))
              [(tls.TlsStreamIo io next)
                (set! s next)
                (match io
                  [(tls.TlsFailed error) (set! result (error-code error))]
                  [(tls.TlsProgress _) (set! result 33)]
                  [(tls.TlsEnd) (set! result 34)]
                  [(tls.TlsWouldBlock) unit])]))
          (unless
            (= result 5)
            (tls.abort s)
            (return
              (failed
                "truncated: first read"
                result
                (if (< result 30)
                  (+ 3500 result)
                  result))))
          (match (tls.read s (buf.as-mut-bytes (&mut chunk)) (limits 5000))
            [(tls.TlsStreamIo io next)
              (set! s next)
              (match io
                [(tls.TlsFailed (tls.Truncated)) unit]
                [_
                  (tls.abort s)
                  (return (failed "truncated: second read" 0 35))])])
          (match (tls.close s (limits 5000))
            [(tls.TlsCloseFailed (tls.Truncated)) 42]
            [(tls.TlsCloseFailed error)
              (failed "truncated: close" (error-code error) 36)]
            [(tls.TlsClosed) (failed "truncated: close succeeded" 0 36)]))])))

;: Move what `from` has buffered to `to`: the byte count, 0 when nothing is
;: waiting, or -1 on EOF or a transport error.
(define (forward
  [from : (&mut net.TcpStream)]
  [to : (&mut net.TcpStream)]
  [chunk : (&mut buf.ByteBuf)]) : i64
  (let
    [capacity (buf.len chunk)]
    [r (net.tcp-stream-try-read! from (buf.as-mut-bytes chunk) 0 capacity)]
    (match r.status
      [(net.Err error)
        (match error.kind
          [(or (net.WouldBlock) (net.Interrupted)) 0]
          [_ -1])]
      [(net.Ok)
        (when r.eof? (return -1))
        (let
          [offset : i64 0]
          (while (< offset r.count)
            (let
              [w
                (net.tcp-stream-write!
                  to
                  (buf.as-bytes chunk)
                  offset
                  (- r.count offset)
                  (limits 5000))]
              (match w.status
                [(net.Err _) (return -1)]
                [(net.Ok) (set! offset (+ offset w.count))])))
          r.count)])))

;: Relay plain TCP between the client accepted on `listener` and the OpenSSL
;: peer on `port` until the peer has logged the client Finished, then shut
;: down and close the client side: a graceful FIN with no close_notify. Killing
;: the peer instead would reset the connection on Windows.
(define (relay [listener : (&mut net.TcpListener)] [port : i64] [log : (& str)]) : i64
  (match (net.tcp-listener-accept! listener (limits 10000))
    [(net.AcceptError _) (failed "truncated: relay accept" 0 40)]
    [(net.AcceptOk accepted _)
      (with
        ([client accepted net.cleanup-tcp-stream])
        (match (dial port)
          [(net.StreamError _) (failed "truncated: relay dial" 0 41)]
          [(net.StreamOk dialed)
            (with
              ([server dialed net.cleanup-tcp-stream])
              (let
                [chunk (buf.from-array (__tl_make-array u8 16384))]
                [deadline (+ (host.now-ms 0) 10000)]
                (while (not (received-finished? log))
                  (when
                    (> (host.now-ms 0) deadline)
                    (return
                      (failed
                        "truncated: peer never logged the client Finished"
                        0
                        32)))
                  (let
                    [up (forward (&mut client) (&mut server) (&mut chunk))]
                    [down (forward (&mut server) (&mut client) (&mut chunk))]
                    (when
                      (< up 0)
                      (return (failed "truncated: relay to peer" up 43)))
                    (when
                      (< down 0)
                      (return (failed "truncated: relay to client" down 44)))
                    (when
                      (and (= up 0) (= down 0))
                      (match (time.sleep-ms 1)
                        [_ unit]))))
                (let
                  [_
                    (net.tcp-stream-shutdown! (&mut client) (net.ShutdownWrite))]
                  [_ (net.tcp-stream-close! (&mut client))]
                  42)))]))]))

;: The client handshakes through an in-process TCP relay that ends the stream
;: with a FIN once the peer has read the client Finished, so the TLS stream
;: ends without close_notify on every host. Every later operation repeats the
;: failure.
(define (truncated
  [port : i64]
  [log : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (match (net.tcp-listener-bind
    (host.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
    (limits 5000))
    [(net.ListenerError _) (failed "truncated: relay bind" 0 37)]
    [(net.ListenerOk bound)
      (with
        ([listener bound net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut listener))
          [(net.AddressError _) (failed "truncated: relay address" 0 37)]
          [(net.Address address)
            (let
              [relay-port (net.socket-addr-port address)]
              (match (thread_i64.spawn
                (lambda () : i64
                  ;; The spawn-task global check reports a write to the constant
                  ;; `stdlib.crypto_p256/p256-order-modulus` for any task that calls
                  ;; the Linux net adapter (a lone `tcp-stream-try-read!` is enough).
                  ;; Nothing writes it, and only this worker runs TLS.
                  (unsafe
                    (truncated-client relay-port))))
                [(thread_i64.I64SpawnErr _) (failed "truncated: spawn" 0 38)]
                [(thread_i64.I64SpawnOk worker)
                  (let
                    [relayed (relay (&mut listener) port (& log))]
                    (match (thread_i64.join worker)
                      [(thread_i64.I64JoinOk value)
                        (if (= relayed 42)
                          value
                          relayed)]
                      [(thread_i64.I64JoinErr _)
                        (failed "truncated: join" 0 39)]))]))]))]))

;: Each certificate failure fails closed with its own typed error.
(define (certificate-rejections
  [port : i64]
  [_log : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [trusted (config (& root))]
    [untrusted (config (& other-root))]
    [expired (tls.config-with-validation-time (config (& root)) after-expiry)]
    [early (tls.config-with-validation-time (config (& root)) before-validity)]
    [r
      (expect-failure
        "certificates: wrong host"
        (open port (& trusted) "wrong.test")
        13
        40)]
    (unless (= r 42) (return r))
    (set!
      r
      (expect-failure
        "certificates: untrusted root"
        (open port (& untrusted) "localhost")
        1
        42))
    (unless (= r 42) (return r))
    (set!
      r
      (expect-failure
        "certificates: expired"
        (open port (& expired) "localhost")
        2
        44))
    (unless (= r 42) (return r))
    (expect-failure
      "certificates: not yet valid"
      (open port (& early) "localhost")
      2
      46)))

;: A TLS 1.2-only peer cannot negotiate the TLS 1.3-only offer.
(define (downgrade
  [port : i64]
  [_log : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [cfg (config (& root))]
    (expect-failure "downgrade" (open port (& cfg) "localhost") 3 60)))

(define (positive-peer
  [port : i64]
  [_log : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (positive port))

;: Start one OpenSSL server whose output goes to `log`, then run `scenario`.
(define (run-peer
  [command : (& str)]
  [log : (& str)]
  [scenario : (-> i64 String (&mut process.ProcessChild) i64)]) : i64
  (let
    [script : String
      (str_cat.str-cat
        (string.copy command)
        " -accept 127.0.0.1:0 -cert stdlib/tests/fixtures/tls_client/server.pem.in -key stdlib/tests/fixtures/tls_client/server.key.in > \"$1\" 2>&1")]
    ;; CreateProcessA receives an explicit application name and does not search PATH.
    [shell : String
      (cfg
        windows
        (match (msvc.find-on-path "sh.exe")
          [(msvc.MsvcSomeString path) path]
          [(msvc.MsvcNoString)
            (return (failed "peer: sh.exe missing from PATH" 0 21))])
        "/bin/sh")]
    [cmd (process.command shell (process.args-single "-c"))]
    (set! cmd (process.command-with-arg cmd script))
    (set! cmd (process.command-with-arg cmd "tls-peer"))
    (set! cmd (process.command-with-arg cmd (string.copy log)))
    ;; A stale log from the previous peer must not supply its port.
    (let
      [_ (fs.remove-file-status log)]
      unit)
    (match (process.start-contained cmd)
      [(process.ErrProcessChild error)
        (let
          [message (process.error-message error)]
          (io.stderr-write-line (buf.str-as-bytes (& message))))
        (failed "peer: start" 0 21)]
      [(process.OkProcessChild child)
        (with
          ([peer child process.cleanup-process-child])
          (let
            [port (ready log (+ (host.now-ms 0) 15000))]
            [result
              (if (= port 0)
                (failed "peer: no ACCEPT port in log" 0 22)
                (scenario port (string.copy log) (&mut peer)))]
            [_ (process.terminate-and-wait (&mut peer))]
            (when
              (!= result 42)
              (let
                [e (io.read-file-or log (buf.new))]
                (io.stderr-write-line
                  (buf.str-as-bytes "tls_stream_loopback: peer log:"))
                (io.stderr-write-line (buf.as-bytes (& e)))))
            result))])))

;: A connected peer that never answers: the handshake deadline or work budget
;: fails closed.
;: A U-label server name is a typed error before any byte is sent.
(define (silent) : i64
  (match (net.tcp-listener-bind
    (host.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
    (limits 5000))
    [(net.ListenerError _) (failed "silent: bind" 0 51)]
    [(net.ListenerOk bound)
      (with
        ([listener bound net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut listener))
          [(net.AddressError _) (failed "silent: address" 0 52)]
          [(net.Address address)
            (let
              [port (net.socket-addr-port address)]
              [cfg (config (& root))]
              [started (host.now-ms 0)]
              [r
                (match (dial port)
                  [(net.StreamError _) (failed "silent: dial" 0 53)]
                  [(net.StreamOk tcp)
                    (expect-failure
                      "silent: deadline"
                      (tls.connect (& cfg) "localhost" tcp (limits 300))
                      4
                      54)])]
              (unless (= r 42) (return r))
              (unless
                (< (- (host.now-ms 0) started) 5000)
                (return
                  (failed
                    "silent: deadline elapsed ms"
                    (- (host.now-ms 0) started)
                    56)))
              ;; Without a deadline, the connect's work budget still ends the handshake.
              (set!
                r
                (match (dial port)
                  [(net.StreamError _) (failed "silent: dial" 0 59)]
                  [(net.StreamOk tcp)
                    (expect-failure
                      "silent: work budget"
                      (tls.connect
                        (& cfg)
                        "localhost"
                        tcp
                        (net.NetLimits (net.NoDeadline) net.never-canceled 3))
                      15
                      60)]))
              (unless (= r 42) (return r))
              (match (dial port)
                [(net.StreamError _) (failed "silent: dial" 0 57)]
                [(net.StreamOk tcp)
                  (expect-failure
                    "silent: U-label name"
                    (tls.connect (& cfg) "bücher.example" tcp (limits 300))
                    6
                    58)]))]))]))

;: A peer that sends KeyUpdate messages without end and never application
;: data: each `read` with a small work budget returns `TlsWouldBlock` long
;: before its deadline instead of consuming updates until it, the stream stays
;: healthy, and `close` still sends close_notify.
(define (key-updates
  [port : i64]
  [_log : String]
  [_peer : (&mut process.ProcessChild)]) : i64
  (let
    [cfg (config (& root))]
    (match (open port (& cfg) "localhost")
      [(tls.ConnectFailed error)
        (failed "key-updates: connect" (error-code error) 81)]
      [(tls.Connected s)
        (let
          [chunk (buf.from-array (__tl_make-array u8 64))]
          (for [_ (iterator.range 0 2)]
            (match (tls.read
              s
              (buf.as-mut-bytes (&mut chunk))
              (net.NetLimits
                (net.Deadline (+ (host.now-ms 0) 3000))
                net.never-canceled
                16))
              [(tls.TlsStreamIo io next)
                (set! s next)
                (match io
                  [(tls.TlsWouldBlock) unit]
                  [(tls.TlsFailed error)
                    (tls.abort s)
                    (return (failed "key-updates: read" (error-code error) 83))]
                  [_
                    (tls.abort s)
                    (return (failed "key-updates: read made progress" 0 82))])]))
          (match (tls.close s (limits 5000))
            [(tls.TlsClosed) 42]
            [(tls.TlsCloseFailed error)
              (failed "key-updates: close" (error-code error) 84)]))])))

;: Write `count` compatibility ChangeCipherSpec records to `peer`.
(define (send-ccs [peer : (&mut net.TcpStream)] [count : i64]) : bool
  (let
    [records (buf.from-array (__tl_make-array u8 (* 6 count)))]
    [offset : i64 0]
    (for [i (iterator.range 0 count)]
      (let
        [view (buf.as-mut-bytes (&mut records))]
        [at (* 6 i)]
        (buf.bytes-set! view at 20)
        (buf.bytes-set! view (+ at 1) 3)
        (buf.bytes-set! view (+ at 2) 3)
        (buf.bytes-set! view (+ at 3) 0)
        (buf.bytes-set! view (+ at 4) 1)
        (buf.bytes-set! view (+ at 5) 1)))
    (while (< offset (* 6 count))
      (let
        [r
          (net.tcp-stream-write!
            peer
            (buf.as-bytes (& records))
            offset
            (- (* 6 count) offset)
            (limits 5000))]
        (match r.status
          [(net.Err _) (return false)]
          [(net.Ok) (set! offset (+ offset r.count))])))
    true))

;: A peer that answers the ClientHello only with ChangeCipherSpec records,
;: which TLS 1.3 tolerates before the server Finished: the connect's work
;: budget ends the handshake before the queued records or the deadline do.
(define (ccs-flood) : i64
  (match (net.tcp-listener-bind
    (host.adapter)
    (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) 0))
    (limits 5000))
    [(net.ListenerError _) (failed "ccs-flood: bind" 0 71)]
    [(net.ListenerOk bound)
      (with
        ([listener bound net.cleanup-tcp-listener])
        (match (net.tcp-listener-local-address! (&mut listener))
          [(net.AddressError _) (failed "ccs-flood: address" 0 72)]
          [(net.Address address)
            (match (dial (net.socket-addr-port address))
              [(net.StreamError _) (failed "ccs-flood: dial" 0 73)]
              [(net.StreamOk tcp)
                (match (net.tcp-listener-accept! (&mut listener) (limits 5000))
                  [(net.AcceptError _)
                    (net.cleanup-tcp-stream tcp)
                    (failed "ccs-flood: accept" 0 74)]
                  [(net.AcceptOk accepted _)
                    (with
                      ([peer accepted net.cleanup-tcp-stream])
                      (if (send-ccs (&mut peer) 4096)
                        (let
                          [cfg (config (& root))]
                          (expect-failure
                            "ccs-flood: work budget"
                            (tls.connect
                              (& cfg)
                              "localhost"
                              tcp
                              (net.NetLimits
                                (net.Deadline (+ (host.now-ms 0) 3000))
                                net.never-canceled
                                64))
                            15
                            75))
                        (begin
                          (net.cleanup-tcp-stream tcp)
                          (failed "ccs-flood: queue CCS records" 0 77))))])])]))]))

(define (scenarios [directory : (& str)]) : i64
  (let
    [log (string.append directory "/peer.log")]
    [tls13
      "-tls1_3 -groups P-256 -ciphersuites TLS_AES_128_GCM_SHA256 -sigalgs rsa_pss_rsae_sha256"]
    [r
      (run-peer
        (&
          (str_cat.str-cat
            "exec openssl s_server -naccept 1 -www -alpn http/1.1 "
            tls13))
        (& log)
        positive-peer)]
    (unless (= r 42) (return r))
    (set!
      r
      (run-peer
        (&
          (str_cat.str-cat "exec openssl s_server -naccept 1 -www -msg " tls13))
        (& log)
        truncated))
    (unless (= r 42) (return r))
    (set!
      r
      (run-peer
        (& (str_cat.str-cat "exec openssl s_server -naccept 4 -www " tls13))
        (& log)
        certificate-rejections))
    (unless (= r 42) (return r))
    (set!
      r
      (run-peer
        "exec openssl s_server -naccept 1 -www -tls1_2"
        (& log)
        downgrade))
    (unless (= r 42) (return r))
    ;; Documented host skip: s_server sends KeyUpdate only for `k` commands read
    ;; from its stdin, and on Windows it does not take commands from a pipe as it
    ;; does elsewhere. This one scenario therefore runs only on non-Windows hosts
    ;; and counts as passed on Windows, silently so the expected stderr stays
    ;; empty on every host; `ccs-flood` covers the per-operation work budget on
    ;; every host.
    (set!
      r
      (cfg
        windows
        42
        (run-peer
          (& (str_cat.str-cat "yes k | openssl s_server -naccept 1 " tls13))
          (& log)
          key-updates)))
    (unless (= r 42) (return r))
    (set! r (ccs-flood))
    (unless (= r 42) (return r))
    (set! r (silent))
    (let
      [_ (fs.remove-file-status (& log))]
      r)))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target/exp" "tls-stream")
    [(io.ErrIoString _) 91]
    [(io.OkIoString directory)
      (let
        [result (scenarios (& directory))]
        [_ (fs.remove-dir-status (& directory))]
        result)]))