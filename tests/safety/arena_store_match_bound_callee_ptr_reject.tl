;; C281: a callee read through a borrowed scrutinee's raw-pointer payload
;; reaches the leaker of its signature, so the call under a scoped arena
;; stays E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "ptr"))
  x)

(defstruct Table
  (run (-> i64 i64)))

(defenum TableRef
  (TableAt (MutPtr Table))
  (TableNone))

(define (use-table [slot : TableRef]) : i64
  (match (& slot)
    [(TableAt entry)
      (unsafe
        ((deref entry).run 41))]
    [(TableNone) 0]))

(define (main) : i64
  (let
    [tables : (Array Table 1) (array (Table leak))]
    [slot : (MutPtr Table)
      (unsafe
        (__tl_array-data tables))]
    (with-scratch (use-table (TableAt slot)))
    0))