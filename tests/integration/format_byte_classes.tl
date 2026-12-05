(import stdlib.format)

;; The five named controls take precedence even when chosen as the delimiter.
(define (named [byte : i64]) : i64
  (let
    [controls : (Array i64 5) (array 0 9 10 13 92)]
    [index : i64 0]
    (while (< index (array-length controls))
      (when (= (array-ref controls index) byte) (return (+ index 1)))
      (set! index (+ index 1)))
    0))

(define (main) : i64
  (let
    [byte : i64 0]
    (while (< byte 256)
      (let
        [control (named byte)]
        [delimiter : i64 0]
        (while (< delimiter 256)
          (let
            [actual
              (format.format-debug-byte-class
                (cast byte : u8)
                (cast delimiter : u8))]
            [printable (and (>= byte 32) (< byte 127))]
            (when (and (> control 0) (!= actual control)) (return 1))
            (when
              (and (= control 0) (= byte delimiter) (!= actual 6))
              (return 2))
            (when
              (and (= control 0) (!= byte delimiter) printable (!= actual 0))
              (return 3))
            (when
              (and
                (= control 0)
                (!= byte delimiter)
                (not printable)
                (!= actual 7))
              (return 4)))
          (set! delimiter (+ delimiter 1))))
      (set! byte (+ byte 1))))
  (unless (= (format.format-debug-byte-width 0) 1) (return 5))
  (unless (= (format.format-debug-byte-width 7) 4) (return 6))
  (unless (= (format.format-debug-byte-width -1) 2) (return 7))
  (unless (= (format.format-debug-byte-width 9223372036854775807) 2) (return 8))
  42)