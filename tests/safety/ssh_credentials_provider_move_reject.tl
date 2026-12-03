(import stdlib.ssh_credentials as credentials)

(define (reuse [provider : (credentials.Provider r)]) : unit
  (credentials.release-provider provider)
  (credentials.release-provider provider))

(define (main) : i64
  42)