(import stdlib.ssh_credentials as credentials)

(define (project [signature : (& credentials.Signature)]) : i64
  signature.data.len)

(define (main) : i64
  42)