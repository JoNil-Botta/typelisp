;# The platform's system trust anchors through one target-independent call.
;#
;# `system-anchors` loads the first Linux CA bundle (`x509_trust_linux`) or
;# the Windows Root registry stores (`x509_trust_windows` over
;# `x509_trust_windows_host`) with `x509_trust.default-limits`. An unavailable,
;# denied, unreadable or malformed store is an `AnchorsErr` naming it, never
;# an empty set. Windows exclusion details are dropped; use
;# `x509_trust_windows` directly to inspect them.
;#
;# ```typelisp
;# (import stdlib.x509_trust as trust)
;# (import stdlib.x509_trust_system as system)
;# (define (main) : i64
;#   (match (system.system-anchors)
;#     [(trust.AnchorsOk _) 42]
;#     [(trust.AnchorsErr _) 42]))
;# ```
(import stdlib.x509_trust as trust)
(cfg (not windows) (import stdlib.x509_trust_linux as linux))
(cfg windows (import stdlib.x509_trust_windows as windows))
(cfg windows (import stdlib.x509_trust_windows_host as registry))

;: Load the current target's system trust anchors.
(define (system-anchors) : trust.Result
  (let
    [limits (trust.default-limits)]
    (cfg
      windows
      (match (windows.system-anchors (& (registry.host-registry)) limits)
        [(windows.SystemErr error _) (trust.AnchorsErr error)]
        [(windows.SystemOk found) (trust.AnchorsOk found.anchors)])
      (linux.system-anchors (& (trust.host-files)) limits))))