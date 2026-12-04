(import stdlib.ssh_credentials as credentials)

(define (fabricate) : credentials.IdentityToken
  (credentials.IdentityToken 1 1 0 1))

(define (main) : i64
  42)