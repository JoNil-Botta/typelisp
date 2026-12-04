(import stdlib.crypto_ed25519 as ed)

(define (forge [octets : (Array u8 32)]) : ed.CurveJob
  (ed.CurveJob octets octets octets octets -1))