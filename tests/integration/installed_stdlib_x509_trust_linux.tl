;# Installed-compiler Linux trust store over the embedded stdlib: the bundle
;# discovery order of `x509_trust_linux` (no file is read).
(import stdlib.string)
(import stdlib.x509_trust_linux as linux)

(define (main) : i64
  (if (and
    (= (linux.bundle-path-count) 4)
    (string.eq
      (& (linux.bundle-path 0))
      (& "/etc/ssl/certs/ca-certificates.crt"))
    (string.eq (& (linux.bundle-path 3)) (& "/etc/ssl/cert.pem")))
    42
    1))