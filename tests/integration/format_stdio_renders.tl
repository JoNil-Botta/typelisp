(import stdlib.io)
(import stdlib.format)

(define (reject-piece [formatter : (&mut format.Formatter)] [_text : (& str)]) : unit
  (when (= formatter.status 0) (set! formatter.status 77)))

(define (main) : i64
  (with-arena
    scratch
    (let
      ;; lint-allow: unused-variable -- used by the format capture.
      [x : bool true]
      (io.println
        "{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}{x}")
      (io.println "{0:x}/{0:X}/{0:o}/{0:b}/{0:04x}" 42)
      (if (=
        (format.format-rendered-display-length
          4
          false
          (format.FormatOptions (cast 32 : char) 0 0 false false 0 true 3))
        3)
        (match (format.format-dispatch-with-piece-writer
          "{:x}"
          (operands 42)
          0
          io.format-stdout-write-raw
          0
          reject-piece)
          [(format.FormatErr status) status]
          [_ 1])
        2))))