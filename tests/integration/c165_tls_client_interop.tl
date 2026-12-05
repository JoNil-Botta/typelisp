;# Exercise the production TLS client against a loopback-only OpenSSL process.
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(cfg windows (import stdlib.msvc))
(import stdlib.net)
(import stdlib.net.ip)
(cfg windows (import stdlib.net_windows as host))
(cfg (not windows) (import stdlib.net_linux as host))
(import stdlib.net.tls_client as tls)
(import stdlib.net.tls_client_hello as hello)
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_transcript as history)
(import stdlib.net.tls_wire as wire)
(import stdlib.process)
(import stdlib.string)
(import stdlib.time)
(import stdlib.x509)
(import stdlib.x509_path as path)
(import stdlib.x509_trust as trust)

(include-str root "stdlib/tests/fixtures/tls_client/root.pem.in")

(define (connect-client) : tls.Start
  (let
    [refs (x509.service-references-new)]
    [limits (x509.service-identity-default-limits)]
    [anchors
      (match (trust.load-pem
        (trust.empty)
        "fixture"
        (buf.str-as-bytes (& root))
        (trust.default-limits))
        [(trust.AnchorsOk value) value]
        [_ (return (tls.StartFailed))])]
    (match (x509.service-reference "127.0.0.1")
      [(x509.ServiceReferenceOk ref)
        (match (x509.service-reference-add! (&mut refs) ref limits)
          [(x509.ServiceReferenceAdded) unit]
          [_ (return (tls.StartFailed))])]
      [_ (return (tls.StartFailed))])
    (let
      [auth
        (tls.Authentication
          anchors
          refs
          (verify.Policy (x509.default-limits) (path.default-limits) limits)
          1798761600000
          verify.verify)]
      (tls.start
        (hello.Offer "sni.test" (buf.new))
        auth
        (tls.system-randomness)
        (wire.default-limits)
        (history.default-limits)))))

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

(define (port-in-file [file : (& str)]) : i64
  (let
    [log (buf.to-string (io.read-file-or file (buf.new)))]
    (read-port (& log))))

(define (ready [file : (& str)] [deadline : i64]) : i64
  (while (< (host.now-ms 0) deadline)
    (let
      [port (with-arena scratch (port-in-file file))]
      (when (> port 0) (return port)))
    (match (time.sleep-ms 10)
      [(time.OkTimeUnit) unit]
      [_ (return 0)]))
  0)

(define (drive
  [c : tls.Client]
  [stream : (&mut net.TcpStream)]
  [limits : net.NetLimits]) : i64
  (let
    [input (buf.from-array (__tl_make-array u8 256))]
    [offset : i64 0]
    [count : i64 0]
    [wrote false]
    [prefix (buf.with-capacity 15)]
    (while true
      (when
        (> (buf.bytes-length (tls.pending (& c))) 0)
        (let
          [n (buf.bytes-length (tls.pending (& c)))]
          (when (> n 7) (set! n 7))
          (let
            [sent
              (net.tcp-stream-write-all! stream (tls.pending (& c)) 0 n limits)]
            (unless
              (and (net.status-ok? sent.status) (= sent.count n))
              (tls.close c)
              (return 11))
            (set! c (tls.acknowledge c sent.count))))
        (continue))
      (match (tls.termination (& c))
        [(tls.Live) unit]
        [(tls.LocalAlert code)
          (tls.close c)
          (return (+ 100 code))]
        [_
          (tls.close c)
          (return 12)])
      (when
        (and (tls.authenticated? (& c)) (not wrote))
        (set! c (tls.write c (buf.str-as-bytes "GET / HTTP/1.0\r\n\r\n")))
        (set! wrote (> (tls.consumed-input (& c)) 0))
        (continue))
      (when
        (> (buf.bytes-length (tls.application-data (& c))) 0)
        (let
          [n (buf.bytes-length (tls.application-data (& c)))]
          (when
            (> n (- 15 (buf.len (& prefix))))
            (set! n (- 15 (buf.len (& prefix)))))
          (wire.buffer-append! (&mut prefix) (tls.application-data (& c)) 0 n))
        (tls.consume! (&mut c)))
      (when
        (tls.peer-closed? (& c))
        (unless
          (tls.local-closed? (& c))
          (set! c (tls.close-write c))
          (continue))
        (tls.close c)
        (return
          (if (trust.bytes-equal?
            (buf.as-bytes (& prefix))
            (buf.str-as-bytes "HTTP/1.0 200 ok"))
            42
            13)))
      (when
        (= offset count)
        (let
          [r
            (net.tcp-stream-read!
              stream
              (buf.as-mut-bytes (&mut input))
              0
              256
              limits)]
          (unless
            (and (net.status-ok? r.status) (> r.count 0))
            (tls.close c)
            (return 14))
          (set! count r.count)
          (set! offset 0)))
      (set!
        c
        (tls.feed
          c
          (buf.bytes-slice-view
            (buf.as-bytes (& input))
            offset
            (- count offset))))
      (set! offset (+ offset (tls.consumed-input (& c)))))
    (tls.close c)
    15))

(define (run-peer [log : (& str)]) : i64
  (let
    [script : String
      "exec openssl s_server -accept 127.0.0.1:0 -naccept 1 -www -tls1_3 -groups P-256 -ciphersuites TLS_AES_128_GCM_SHA256 -sigalgs rsa_pss_rsae_sha256 -cert stdlib/tests/fixtures/tls_client/server.pem.in -key stdlib/tests/fixtures/tls_client/server.key.in > \"$1\" 2>&1"]
    ;; CreateProcessA receives an explicit application name and does not search PATH.
    [shell : String
      (cfg
        windows
        (match (msvc.find-on-path "sh.exe")
          [(msvc.MsvcSomeString path) path]
          [(msvc.MsvcNoString)
            (io.stderr-write-line (buf.str-as-bytes "sh.exe missing from PATH"))
            (return 21)])
        "/bin/sh")]
    [cmd (process.command shell (process.args-single "-c"))]
    (set! cmd (process.command-with-arg cmd script))
    (set! cmd (process.command-with-arg cmd "tls-peer"))
    (set! cmd (process.command-with-arg cmd (string.copy log)))
    (match (process.start-contained cmd)
      [(process.ErrProcessChild error)
        (let
          [message (process.error-message error)]
          (io.stderr-write-line (buf.str-as-bytes (& message))))
        21]
      [(process.OkProcessChild child)
        (with
          ([peer child process.cleanup-process-child])
          (let
            [deadline (+ (host.now-ms 0) 15000)]
            [port (ready log deadline)]
            [limits
              (net.NetLimits (net.Deadline deadline) net.never-canceled 8192)]
            [result
              (if (= port 0)
                22
                (match (net.tcp-stream-connect
                  (host.adapter)
                  (net.V4 (net.SocketAddrV4 (ip.ipv4 127 0 0 1) port))
                  limits)
                  [(net.StreamError _) 23]
                  [(net.StreamOk connected)
                    (with
                      ([stream connected net.cleanup-tcp-stream])
                      (match (connect-client)
                        [(tls.Started c) (drive c (&mut stream) limits)]
                        [_ 24]))]))]
            (match (process.terminate-and-wait (&mut peer))
              [(process.OkProcessOutput _) result]
              [_ 25])))])))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target/exp" "tls-interop")
    [(io.ErrIoString _) 31]
    [(io.OkIoString directory)
      (let
        [log (string.append (& directory) "/peer.log")]
        [result (run-peer (& log))]
        (unless
          (= result 42)
          (let
            [e (io.read-file-or (& log) (buf.new))]
            (when
              (> (buf.len (& e)) 0)
              (io.stderr-write-line (buf.as-bytes (& e))))))
        (let
          [_ (fs.remove-file-status (& log))]
          [_ (fs.remove-dir-status (& directory))]
          result))]))