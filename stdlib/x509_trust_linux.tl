;# Linux system trust-anchor discovery over a fixed bundle-file order.
;#
;# `system-anchors` checks, in order, `/etc/ssl/certs/ca-certificates.crt`
;# (Debian/Ubuntu `update-ca-certificates` output), then the compatibility paths
;# `/etc/pki/tls/certs/ca-bundle.crt`, `/etc/ssl/ca-bundle.pem` and
;# `/etc/ssl/cert.pem`. The first file that exists is authoritative: a denied,
;# unreadable, malformed or empty file is an error naming that path, and later
;# candidates are not tried. With no candidate present the result is
;# `Unavailable`. Directories, `SSL_CERT_FILE` and `SSL_CERT_DIR` are never
;# consulted; pass such paths to `x509_trust.load-path` explicitly. Symlinks
;# are followed as by a normal open. Bundle anchors carry no restrictions.
;#
;# ```typelisp
;# (import stdlib.x509_trust as trust)
;# (import stdlib.x509_trust_linux as linux)
;# (define (main) : i64
;#   (if (= (linux.bundle-path-count) 4) 42 1))
;# ```
(import stdlib.iterator)
(import stdlib.x509_trust as trust)

;: Number of candidate bundle paths.
(define (bundle-path-count) : i64
  4)

;: Candidate bundle `index` in discovery order.
(define (bundle-path [index : i64]) : String
  (match index
    [0 "/etc/ssl/certs/ca-certificates.crt"]
    [1 "/etc/pki/tls/certs/ca-bundle.crt"]
    [2 "/etc/ssl/ca-bundle.pem"]
    [_ "/etc/ssl/cert.pem"]))

;: Load the first existing system bundle through `files`.
(define (system-anchors [files : (& trust.Files)] [limits : trust.Limits]) : trust.Result
  (for [index (iterator.range 0 (bundle-path-count))]
    (let
      [path : String (bundle-path index)]
      (match (trust.load-file
        (trust.empty)
        (trust.LinuxBundle (bundle-path index))
        path
        files
        limits)
        [(trust.AnchorsErr error)
          (match error.kind
            [(trust.Unavailable) unit]
            [_ (return (trust.AnchorsErr error))])]
        [(trust.AnchorsOk set) (return (trust.AnchorsOk set))])))
  (trust.fail (trust.Unavailable) (trust.LinuxBundle "no candidate bundle")))