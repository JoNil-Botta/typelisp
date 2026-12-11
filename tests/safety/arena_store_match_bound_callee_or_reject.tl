;; C281: a callee bound by an or-pattern keeps the conservative untyped
;; binding, so the leaking call under a scoped arena stays E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "or"))
  x)

(defstruct Table
  (run (-> i64 i64)))

(defenum TableResult
  (TableOk Table)
  (TableCached Table)
  (TableErr i64))

(define (table) : TableResult
  (TableCached (Table leak)))

(define (use-table) : i64
  (match (table)
    [(or (TableOk entry) (TableCached entry)) (entry.run 41)]
    [(TableErr code) code]))

(define (main) : i64
  (with-scratch (use-table))
  0)