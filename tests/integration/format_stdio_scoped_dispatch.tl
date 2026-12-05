(import stdlib.comptime)
(import stdlib.format)
(import stdlib.io)
(import stdlib.string)

(defstruct WriterChange
  (context i64))

(define (replacement [context : i64] [piece : String]) : i64
  (if (= context 7)
    (begin
      (io.print "[{}]" piece)
      0)
    77))

(define (format-write
  [value : (& WriterChange)]
  [formatter : (&mut format.Formatter)]) : unit
  (set! formatter.context value.context)
  (set! formatter.write-raw replacement))

(defmacro (print-number [number : comptime.Expr]) : unit
  `(stdlib.io.println "{0:04}/{0:1}/{0}" ,number))

(define (write-outside [text : (& owner str)]) : unit
  (io.println "<{}> {:6}" text text))

(define (main) : i64
  (with-arena
    scratch
    (let
      [text (string.int->string 42)]
      (write-outside (& text)))
    (print-number 7)
    (io.println "{:04}/{}tail" 7 (WriterChange 7))
    0))