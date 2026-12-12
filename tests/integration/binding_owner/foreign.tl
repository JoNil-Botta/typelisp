(extern (probe [phase : i64]) : i64 (:symbol "tl_data_check"))
(extern word (:symbol "tl_data_word") : i64)

(define (run [f : (-> i64 i64)]) : i64
  (+ word 35 (f 0)))

(define (read) : i64
  (run probe))