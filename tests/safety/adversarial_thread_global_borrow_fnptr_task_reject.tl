;; A task assigning a borrowed global through a global function value is rejected at spawn.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(defstruct Big
  (a i64)
  (b i64)
  (c i64)
  (d i64))

(define g : Big
  (Big 1 2 3 4))

(define (field-a [r : (& r Big)]) : (& r i64)
  (& r.a))

(define (read [r : (& r i64)] [n : i64]) : i64
  (+ n (deref r)))

(define (rebind!) : unit
  (set! g (Big 9 9 9 9)))

(define gf : (-> unit)
  rebind!)

(define (main) : i64
  (read
    (field-a (& g))
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (gf)
            0))))))