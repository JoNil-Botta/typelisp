(import stdlib.crypto_curve25519_field as fe)

(define (admit) : fe.CanonicalAdmission
  (fe.CanonicalAdmission (cast 1 : u64)))