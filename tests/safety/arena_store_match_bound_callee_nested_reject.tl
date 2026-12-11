;; C281: a callee bound inside a nested variant pattern keeps the conservative
;; untyped binding, so the leaking call under a scoped arena stays E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "nested"))
  x)

(defstruct Table
  (run (-> i64 i64)))

(defenum Inner
  (InnerOk Table)
  (InnerErr i64))

(defenum Outer
  (OuterOk Inner)
  (OuterErr i64))

(define (table) : Outer
  (OuterOk (InnerOk (Table leak))))

(define (use-table) : i64
  (match (table)
    [(OuterOk (InnerOk entry)) (entry.run 41)]
    [(OuterOk (InnerErr code)) code]
    [(OuterErr code) code]))

(define (main) : i64
  (with-scratch (use-table))
  0)