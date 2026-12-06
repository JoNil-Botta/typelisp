(import stdlib.net.tls_client_verify as verify)

(define (forge [key : verify.PublicKey]) : verify.VerifiedLeaf
  (verify.VerifiedLeaf key 0 0))

(define (main) : i64
  0)