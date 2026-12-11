;; C277: a callee read from a match-bound variant payload has the payload's
;; declared type, so the call reaches its signature bucket. An address-taken
;; leaker of another signature is not reached, as in the Windows winsock
;; table call `(table.socket ...)` on a `(WinsockTableOk table)` binding.
(import stdlib.string)

(define leaked : String
  "")

(define (leak-flag [_x : i64] [_y : i64]) : bool
  (set! leaked (string.append "leak-" "flag"))
  true)

(define (step [x : i64]) : i64
  (+ x 1))

(defstruct Table
  (run (-> i64 i64)))

(defenum TableResult
  (TableOk Table)
  (TableErr i64))

(define (table) : TableResult
  (TableOk (Table step)))

(define (use-table) : i64
  (match (table)
    [(TableOk entry) (entry.run 41)]
    [(TableErr code) code]))

(define (main) : i64
  (let
    [_keep : (-> i64 i64 bool) leak-flag]
    (with-scratch (use-table))))