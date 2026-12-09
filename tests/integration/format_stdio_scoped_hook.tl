(import stdlib.format)
(import stdlib.io)
(import stdlib.string)

(defstruct Tag
  (context i64))

(define (replacement [context : i64] [piece : String]) : i64
  (if (= context 7)
    (begin
      (io.print "[{}]" piece)
      0)
    77))

(define (format-write [value : (& Tag)] [formatter : (&mut format.Formatter)]) : unit
  (set! formatter.context value.context)
  (set! formatter.write-raw replacement))

(define (main) : i64
  (with-arena
    scratch
    (let
      [text (string.int->string 42)]
      (io.println "{:?}<{}>{} {:?} {}" 1 (Tag 7) 5 2 text)
      0)))