;# Installed-compiler Windows trust store over the embedded stdlib: the registry
;# `Blob` parser of `x509_trust_windows` on a malformed element, and on Windows
;# the live ntdll registry adapter of `x509_trust_windows_host` (either outcome
;# of the host's stores counts; nothing is fetched).
(import stdlib.byte_buf)
(import stdlib.x509_trust_windows as windows)
(cfg windows (import stdlib.x509_trust as trust))
(cfg windows (import stdlib.x509_trust_windows_host as host))

(define (malformed?) : bool
  (let
    [blob : byte_buf.ByteBuf (byte_buf.new)]
    (match (windows.parse-element (byte_buf.as-bytes (& blob)))
      [(windows.ElementMalformed _) true]
      [_ false])))

(define (host-store?) : bool
  (cfg
    windows
    (match (windows.system-anchors
      (& (host.host-registry))
      (trust.default-limits))
      [(windows.SystemOk _) true]
      [(windows.SystemErr _ _) true])
    true))

(define (main) : i64
  (if (and (malformed?) (host-store?))
    42
    1))