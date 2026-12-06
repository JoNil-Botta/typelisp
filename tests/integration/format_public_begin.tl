(import stdlib.format)
(import stdlib.io)

(define selector-count : i64
  0)

(define (write-piece [_context : i64] [text : String]) : i64
  (io.print "{}" text)
  77)

(define (literal-status-ok?) : bool
  (let
    [formatter (format.formatter-writer 0 write-piece)]
    [status : i64
      (format.format-parse
        "text"
        (operands)
        (begin
          (set! selector-count (+ selector-count 1))
          (&mut formatter)))]
    (and (= status 77) (= selector-count 2))))

(define (field-status-ok?) : bool
  (set! selector-count 0)
  (let
    [first (format.formatter-writer 0 write-piece)]
    [second (format.formatter-writer 0 write-piece)]
    [status : i64
      (format.format-parse
        "{}"
        (operands 42)
        (begin
          (set! selector-count (+ selector-count 1))
          (if (= selector-count 2)
            (&mut second)
            (&mut first))))]
    (and (= status 77) (= selector-count 3) (= second.status 0))))

(define (main) : i64
  (if (and (literal-status-ok?) (field-status-ok?))
    42
    1))