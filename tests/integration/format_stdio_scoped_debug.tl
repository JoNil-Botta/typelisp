(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (with-arena
    scratch
    (let
      [text (string.int->string 42)]
      (io.println "{:?} {}" 1 2)
      (io.println "{:x?};{:X?};{:?}" 255 255 text)
      (io.println "{:?} {:?} {:?} {}" true 1.5 "q" "tail")
      (io.print "{:>5?};{:<4?};\n" 7 text)
      (io.eprintln "{:?} {}" -3 text)
      0)))