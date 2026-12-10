;; C254: soundness check — a same-signature hydrated Extern function that
;; stores an ambient allocation through a mutable argument must still trigger
;; E0205 when address-taken and matched by an indirect callback under a scoped
;; arena.
(import stdlib.process)

(define (ok-append
  [_env : (&mut env process.ProcessEnvVec)]
  [_k : String]
  [_v : String]) : unit
  unit)

(define (call-append
  [cb : (-> (&mut env process.ProcessEnvVec) String String unit)]
  [env : (&mut env process.ProcessEnvVec)]) : unit
  (cb env "A" "1"))

(define (main) : i64
  (let
    [_keep : (-> (&mut env process.ProcessEnvVec) String String unit)
      process.env-vec-append!]
    [env : process.ProcessEnvVec (process.env-vec-new)]
    (with-arena scratch (call-append ok-append (&mut env)))
    0))