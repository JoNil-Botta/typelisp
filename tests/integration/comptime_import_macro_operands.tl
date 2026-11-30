(import comptime_import_picks)
(import comptime_import_picks as p)

(defmacro (identity [value : i64]) : i64
  value)

(define (main) : i64
  (let
    [score : i64 0]
    (when
      (comptime_import_picks.pick (type bool) true)
      (set! score (+ score 10)))
    (unless (p.pick (type bool) false) (set! score (+ score 10)))
    (when (= (p.plain (p.addn 2 3)) 5) (set! score (+ score 10)))
    (+ score (identity (p.pick (type i64) 12)))))