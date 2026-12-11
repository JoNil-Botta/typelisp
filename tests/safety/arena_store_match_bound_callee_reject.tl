;; C277: soundness check — a match-bound payload whose function field has the
;; leaker's signature still reaches it, so the call under a scoped arena stays
;; E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "payload"))
  x)

(defstruct Table
  (run (-> i64 i64)))

(defenum TableResult
  (TableOk Table)
  (TableErr i64))

(define (table) : TableResult
  (TableOk (Table leak)))

(define (use-table) : i64
  (match (table)
    [(TableOk entry) (entry.run 41)]
    [(TableErr code) code]))

(define (main) : i64
  (with-scratch (use-table))
  0)