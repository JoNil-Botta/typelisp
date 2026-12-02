(import stdlib.net_idna as idna)

(define (main) : i64
  (let
    [forged : idna.CanonicalDomain
      (idna.CanonicalDomain "unchecked" (make-array u8 127) 1 false)]
    (idna.label-count (& forged))))