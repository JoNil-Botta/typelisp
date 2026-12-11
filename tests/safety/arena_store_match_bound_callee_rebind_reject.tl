;; C281: an inner match that rebinds an outer payload name shadows the outer
;; typed binding, so the call through it reaches the inner payload's leaker
;; and the call under a scoped arena stays E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (step [x : i64]) : i64
  (+ x 1))

(define (leak [x : i64] [y : i64]) : i64
  (set! leaked (string.append "leak-" "rebind"))
  (+ x y))

(defstruct Table
  (run (-> i64 i64)))

(defstruct LeakTable
  (run (-> i64 i64 i64)))

(defenum TableResult
  (TableOk Table)
  (TableErr i64))

(defenum LeakResult
  (LeakOk LeakTable)
  (LeakErr i64))

(define (table) : TableResult
  (TableOk (Table step)))

(define (leak-table) : LeakResult
  (LeakOk (LeakTable leak)))

(define (use-table) : i64
  (match (table)
    [(TableOk entry)
      (+
        (entry.run 40)
        (match (leak-table)
          [(LeakOk entry) (entry.run 41 1)]
          [(LeakErr _) 0]))]
    [(TableErr _) 0]))

(define (main) : i64
  (with-scratch (use-table))
  0)