;; An extern function passed as a value beside another module's global.
(extern (data-check [phase : i64]) : i64 (:symbol "tl_data_check"))

(define (apply-zero [f : (-> i64 i64)]) : i64
  (f 0))

;; The C data holds its initial values, so the check answers 0.
(define (extern-value) : i64
  (+ (apply-zero data-check) 42))