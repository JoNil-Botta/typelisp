;# Installed-compiler TLS client over the embedded stdlib: start a client with a
;# pinned P-256 anchor and check, offline, that its first flight is exactly one
;# handshake record holding a ClientHello that names the requested server.
(import stdlib.byte_buf as buf)
(import stdlib.net.tls_client as tls)
(import stdlib.net.tls_client_hello as hello)
(import stdlib.net.tls_client_verify as verify)
(import stdlib.net.tls_transcript as history)
(import stdlib.net.tls_wire as wire)
(import stdlib.string)
(import stdlib.x509)
(import stdlib.x509_path as path)
(import stdlib.x509_trust as trust)

;; The generated P-256 root of stdlib/tests/fixtures/x509_path/chains.in.
(define root-hex : String
  "308201a53082014ba00302010202016a300a06082a8648ce3d040302303a311e301c060355040a0c15547970654c697370207061746820666978747572653118301606035504030c0f5061746820526f6f7420502d323536301e170d3236303130313030303030305a170d3336303130313030303030305a303a311e301c060355040a0c15547970654c697370207061746820666978747572653118301606035504030c0f5061746820526f6f7420502d3235363059301306072a8648ce3d020106082a8648ce3d0301070342000432ec3ec68014b8752266fccda90059f399a1271b69681186eab953ba02766367c9c40b53cb12e10963853f15378a8e9a5bc7a1c6bfd71c22591daef62a0f089aa3423040300f0603551d130101ff040530030101ff300e0603551d0f0101ff040403020106301d0603551d0e04160414ddddfef0f7f5bd901356cd164cc083023c2717b8300a06082a8648ce3d0403020348003045022100b4994ed6aee568486bc2f769d182ef938dc0130722c6b51d5157a6b5f55b41b0022076d7e2daff71b03adbe39db8f1a03a0e8fc8c416e54bac6c2d9a6f31256e02c3")

(define (hex-bytes [hex : (& hex str)]) : buf.ByteBuf
  (let
    [out (buf.new)]
    [index : i64 0]
    (while (< (+ index 1) (string.string-length hex))
      (let
        [high (string.string-ref hex index)]
        [low (string.string-ref hex (+ index 1))]
        (set!
          out
          (buf.push out (cast (+ (* 16 (nibble high)) (nibble low)) : u8)))
        (set! index (+ index 2))))
    out))

(define (nibble [value : char]) : i64
  (if (<= value '9')
    (- (cast value : i64) 48)
    (- (cast value : i64) 87)))

(define (start-client) : tls.Start
  (let
    [root (hex-bytes (& root-hex))]
    [anchors
      (match (trust.load-der
        (trust.empty)
        "e_root"
        (buf.as-bytes (& root))
        (trust.default-limits))
        [(trust.AnchorsOk value) value]
        [_ (return (tls.StartFailed))])]
    [refs (x509.service-references-new)]
    [limits (x509.service-identity-default-limits)]
    (match (x509.service-reference "example.test")
      [(x509.ServiceReferenceOk ref)
        (match (x509.service-reference-add! (&mut refs) ref limits)
          [(x509.ServiceReferenceAdded) unit]
          [_ (return (tls.StartFailed))])]
      [_ (return (tls.StartFailed))])
    (tls.start
      (hello.Offer "example.test" (buf.new))
      (tls.Authentication
        anchors
        refs
        (verify.Policy (x509.default-limits) (path.default-limits) limits)
        1798761600000
        verify.verify)
      (tls.system-randomness)
      (wire.default-limits)
      (history.default-limits))))

;; Whether `name` occurs in `flight` from byte `from` on.
(define (names? [flight : (& bytes)] [from : i64] [name : (& str)]) : bool
  (let
    [width (string.string-length name)]
    [start from]
    (while (<= (+ start width) (buf.bytes-length flight))
      (let
        [index : i64 0]
        (while (and
          (< index width)
          (=
            (cast (buf.bytes-ref flight (+ start index)) : i64)
            (cast (string.string-ref name index) : i64)))
          (set! index (+ index 1)))
        (when (= index width) (return true)))
      (set! start (+ start 1)))
    false))

;; One TLS 1.x handshake record (type 22) whose length covers the whole flight,
;; carrying a ClientHello (handshake type 1) that names the server.
(define (client-hello? [flight : (& bytes)]) : bool
  (let
    [count (buf.bytes-length flight)]
    (and
      (> count 9)
      (= (buf.bytes-ref flight 0) (cast 22 : u8))
      (= (buf.bytes-ref flight 1) (cast 3 : u8))
      (=
        (+
          (* 256 (cast (buf.bytes-ref flight 3) : i64))
          (cast (buf.bytes-ref flight 4) : i64))
        (- count 5))
      (= (buf.bytes-ref flight 5) (cast 1 : u8))
      (names? flight 9 "example.test"))))

(define (main) : i64
  (match (start-client)
    [(tls.Started c)
      (let
        [ok (client-hello? (tls.pending (& c)))]
        (tls.close c)
        (if ok
          42
          1))]
    [_ 2]))