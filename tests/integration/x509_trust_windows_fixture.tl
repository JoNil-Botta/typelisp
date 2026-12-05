;; Give the native reader two private HKCU-backed hives. reg.exe is only
;; fixture setup/cleanup; the live-store program contains no process launcher.
(import stdlib.asn1_der as der)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.env)
(import stdlib.fs)
(cfg windows (import stdlib.io))
(import stdlib.process)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.x509_trust as trust)
(import stdlib.x509_trust_windows as windows)
(cfg windows (import stdlib.x509_trust_windows_host as host))

(include-str ec-acc "stdlib/tests/fixtures/x509/ec-acc.hex.in")
(include-str trustwave "stdlib/tests/fixtures/x509/trustwave-p256.hex.in")

(define (fixture-key) : String
  (str_cat.str-cat
    "Software\\TypeLisp-X509-test-"
    (string.int->string (fs.process-id))))

(define (fixture-path [hive : windows.Hive] [path : String]) : String
  (str_cat.str-cat
    (fixture-key)
    (match hive
      [(windows.CurrentUser) "\\User\\"]
      [(windows.Machine) "\\Machine\\"])
    path))

(cfg
  windows
  (define (fixture-registry) : windows.Registry
    (windows.Registry
      (lambda ([hive : windows.Hive] [path : String] [cap : i64]) : windows.KeyList
        (host.host-subkeys (windows.CurrentUser) (fixture-path hive path) cap))
      (lambda ([hive : windows.Hive]
        [path : String]
        [name : String]
        [cap : i64]) : windows.ValueRead
        (host.host-value
          (windows.CurrentUser)
          (fixture-path hive path)
          name
          cap)))))

(define (reg-command [action : String] [path : String]) : process.ProcessCommand
  (process.command
    (str_cat.str-cat (env.var-value "SystemRoot") "\\System32\\reg.exe")
    (process.args-cons
      action
      (process.args-single (str_cat.str-cat "HKCU\\" path)))))

(define (write-blob [leaf : String] [blob : String]) : bool
  (let
    [path : String
      (str_cat.str-cat (windows.store-path 2) "\\Certificates\\" leaf)]
    [cmd : process.ProcessCommand
      (reg-command "add" (fixture-path (windows.Machine) path))]
    (for [arg (array "/v" "Blob" "/t" "REG_BINARY" "/d" blob "/f")]
      (set! cmd (process.command-with-arg cmd arg)))
    (process.result-success? (process.output cmd))))

(define (check-fixture [registry : (& windows.Registry)]) : bool
  ;; Property 32, 1370 bytes of independently sourced EC-ACC DER.
  (unless
    (write-blob
      "a"
      (str_cat.str-cat "20000000010000005a050000" (string.copy (& ec-acc))))
    (return false))
  (match (windows.system-anchors registry (trust.default-limits))
    [(windows.SystemOk loaded)
      (unless (= (trust.count (& loaded.anchors)) 1) (return false))
      (let
        [root (trust.anchor-at (& loaded.anchors) 0)]
        (match (sha.digest (byte_buf.as-bytes (& root.certificate.der)))
          [(sha.Sha256FinalizeOk hash)
            (let
              [digest : String (sha.to-hex (& hash))]
              (unless
                (string.eq
                  (& digest)
                  "88497f01602f3154246ae28c4d5aef10f1d87ebb76626f4ae0b7f95ba7968799")
                (return false)))]
          [_ (return false)]))]
    [_ (return false)])
  ;; An unsupported policy (83) still requires validating the certificate
  ;; (32). This 612-byte DER's named KeyUsage bits have a trailing zero octet.
  (unless
    (write-blob
      "b"
      (str_cat.str-cat
        "5300000001000000020000003000200000000100000064020000"
        (string.copy (& trustwave))))
    (return false))
  (match (windows.system-anchors registry (trust.default-limits))
    [(windows.SystemErr error _)
      (match (& error.source)
        [(trust.WindowsStore name)
          (and
            (string.eq
              name
              "HKLM\\SOFTWARE\\Microsoft\\SystemCertificates\\ROOT")
            (match (& error.kind)
              [(trust.Malformed issue 1)
                (and
                  (= issue.offset 495)
                  (match (& issue.kind)
                    [(der.InvalidValue) true]
                    [_ false]))]
              [_ false]))]
        [_ false])]
    [_ false]))

(define (main) : i64
  (cfg
    windows
    (begin
      (match (host.host-subkeys (windows.CurrentUser) (fixture-key) 1)
        [(windows.KeysMissing) unit]
        [_
          (io.println
            "Private registry fixture key already exists or is inaccessible")
          (return 1)])
      (let
        [valid : bool (check-fixture (& (fixture-registry)))]
        [cleanup : process.ProcessCommand
          (process.command-with-arg (reg-command "delete" (fixture-key)) "/f")]
        (unless
          (process.result-success? (process.output cleanup))
          (io.println "Private registry fixture cleanup failed")
          (return 2))
        (unless
          valid
          (io.println "Private registry fixture result mismatch")
          (return 3))
        42))
    42))