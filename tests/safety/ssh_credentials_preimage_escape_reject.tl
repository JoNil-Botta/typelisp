(module ssh_credentials_preimage_escape_reject)

(import stdlib.byte_buf as buf)
(import stdlib.ssh_credentials as credentials)

(defstruct Context
  (retained (-> i64)))

(define (enumerate!
  [_context : (&mut Context)]
  [_sink : (&mut (credentials.IdentitySink ctl r))]) : credentials.Status
  Done)

(define (sign!
  [context : (&mut Context)]
  [_source : i64]
  [_algorithm : credentials.SignatureAlgorithm]
  [preimage : (& input bytes)]
  [_sink : (&mut (credentials.SignSink ctl r))]) : credentials.Status
  (set!
    context.retained
    (lambda () : i64
      (buf.bytes-length preimage)))
  Done)

(define (close! [_context : (&mut Context)]) : credentials.Status
  Done)

(import (credentials.backend
  ssh_credentials_preimage_escape_reject
  adapter.Context
  adapter.enumerate!
  adapter.sign!
  adapter.close!
  ssh_credentials_preimage_escape_reject.registered) as registered)

(define (dispatch
  [provider : (&mut registered.Provider)]
  [token : credentials.IdentityToken]
  [preimage : (& bytes)]
  [control : (&mut (credentials.CallControl cancel-life))]) : credentials.SignResult
  (registered.sign! provider token Ed25519 preimage control))

(define (main) : i64
  42)