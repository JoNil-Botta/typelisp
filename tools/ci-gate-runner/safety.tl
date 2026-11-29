(import stdlib.io)
(import stdlib.fs)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as words)
(import process as proc)

(define (run-row
  [line : (& line str)]
  [dir : (& dir str)]
  [tools : (& tools proc.Toolchain)]) : bool
  (let
    [row : words.Vec (proc.split line (cast '|' : u8))]
    (unless
      (= (words.len (& row)) 5)
      (io.eprintln "safety-corpus: malformed runtime row {}" line)
      (return false))
    (let
      [id : String (words.get (& row) 0 "")]
      [mode : String (words.get (& row) 1 "")]
      [stem : String (fs.path-join dir (words.get (& row) 2 ""))]
      [expected : i64 (proc.number (words.get (& row) 3 "") 4294967295)]
      [needle : String (words.get (& row) 4 "")]
      (unless
        (and
          (>= expected 0)
          (or
            (string.eq (& mode) "run-exit")
            (and
              (string.eq (& mode) "run-trap")
              (> (string.string-length (& needle)) 0))))
        (io.eprintln "safety-corpus: invalid runtime expectation for {}" (& id))
        (return false))
      (unless (proc.assemble-link (& stem) tools false 0) (return false))
      (let
        [status : i64
          (proc.run (proc.program-path (& stem)) (& (words.new)) (& stem) 0)]
        [err : String (string.append (& stem) ".err")]
        (unless
          (= status expected)
          (io.eprintln
            "FAIL: {} expected {} exit {}, got {}"
            (& id)
            (& mode)
            expected
            (proc.status-text status))
          (proc.dump-streams (& stem))
          (return false))
        (unless
          (if (string.eq (& mode) "run-exit")
            (proc.file-empty? (& err))
            (string.contains (proc.read-text (& err)) (& needle)))
          (io.eprintln "FAIL: {} stderr expectation failed" (& id))
          (proc.dump-streams (& stem))
          (return false))
        (proc.write-text!
          (string.append (& stem) ".exit")
          (str_cat.str-cat (proc.status-text status) "\n"))))))

(define (verify
  [list : (& list str)]
  [dir : (& dir str)]
  [count-path : (& count-path str)]
  [tools : (& tools proc.Toolchain)]) : i64
  (let
    [lines : words.Vec (proc.read-lines list)]
    [count : i64 (words.len (& lines))]
    [index : i64 0]
    (while (< index count)
      (unless
        (with-scratch (run-row (words.get (& lines) index "") dir tools))
        (return 1))
      (set! index (+ index 1)))
    (if (and
      (> count 0)
      (proc.write-text!
        count-path
        (str_cat.str-cat (string.int->string count) "\n")))
      0
      1)))