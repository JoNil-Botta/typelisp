;; Indirect call via struct field / read-only global fn-ptr mutating a global in a spawned task.
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Hooks
  (run (-> unit)))

(define g : i64
  0)

(define (mutate!) : unit
  (set! g 7))

(define hooks : Hooks
  (Hooks mutate!))

(define (invoke [h : (& h Hooks)]) : i64
  (let
    [f : (-> unit) h.run]
    (f)
    0))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (invoke (& hooks))))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))