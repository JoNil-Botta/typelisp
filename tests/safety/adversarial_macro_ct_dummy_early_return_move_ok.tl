;; #7863 metamorphic macro corpus: a helper is a `[comptime T : type]` template instantiated at i64;
;; the program must be accepted.
(import stdlib.string)

(define (take [s : String]) : i64
  (string.string-length (& s)))

(define (f [comptime T : type] [s : String] [flag : bool]) : i64
  (begin
    (when flag (return (take s)))
    (+ 100 (take s))))

(define (main) : i64
  (+
    (f (type i64) (string.copy "ab") true)
    (f (type i64) (string.copy "abc") false)))