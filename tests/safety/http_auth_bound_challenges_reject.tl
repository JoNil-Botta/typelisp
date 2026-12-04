(import stdlib.net.http_auth)
(import stdlib.net.http_auth_wire as wire)

(define (frame-builder) : (->
    wire.OriginCredential
    (& c http_auth.HttpAuthChallenges)
    (&mut r wire.ApprovedHead)
    i64
    wire.FrameResult)
  wire.build-frame)

(define (main) : i64
  42)