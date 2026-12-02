(import stdlib.io)
(cfg windows (import stdlib.fs))
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as words)
(import process as proc)

(cfg
  windows
  (define (link-row
    [stem : (& stem str)]
    [artifact : (& artifact str)]
    [tools : (& tools proc.Toolchain)]) : bool
    (let
      [fields : words.Vec (proc.split artifact (cast '|' : u8))]
      [kind : String (words.get (& fields) 1 "")]
      [selected : String (words.get (& fields) 2 "")]
      [archive : String (words.get (& fields) 7 "")]
      [direct : bool (string.eq (& kind) "coff-object")]
      [expected : String
        (string.append
          stem
          (if direct
            ".obj"
            ".s"))]
      (unless
        (and
          (= (words.len (& fields)) 8)
          (or direct (string.eq (& kind) "assembly"))
          (or
            (string.eq (& archive) "stdlib-archive")
            (string.eq (& archive) "none"))
          (string.eq (& selected) (& expected))
          (> (fs.file-size (& selected)) 0))
        (io.eprintln "safety-corpus: invalid Windows COFF artifact for {}" stem)
        (return false))
      (if direct
        (proc.link-object
          stem
          tools
          "_tl_start"
          (string.eq (& archive) "stdlib-archive")
          false
          0)
        (proc.assemble-link stem tools false 0)))))

(define (run-row
  [line : (& line str)]
  [tools : (& tools proc.Toolchain)]
  [_artifact : (& str)]) : bool
  (let
    [row : words.Vec (proc.split line (cast '|' : u8))]
    (unless
      (= (words.len (& row)) 5)
      (io.eprintln "safety-corpus: malformed runtime row {}" line)
      (return false))
    (let
      [id : String (words.get (& row) 0 "")]
      [mode : String (words.get (& row) 1 "")]
      [stem : String (words.get (& row) 2 "")]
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
      (unless
        (cfg
          windows
          (link-row (& stem) _artifact tools)
          (proc.assemble-link (& stem) tools false 0))
        (return false))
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
  [count-path : (& count-path str)]
  [_artifact-path : (& str)]
  [tools : (& tools proc.Toolchain)]) : i64
  (let
    [lines : words.Vec (proc.read-lines list)]
    [count : i64 (words.len (& lines))]
    [_artifacts : words.Vec
      (cfg windows (proc.read-lines _artifact-path) (words.new))]
    [index : i64 0]
    (cfg
      windows
      (unless
        (= count (words.len (& _artifacts)))
        (io.eprintln
          "safety-corpus: Windows COFF artifact count differs from runtime row count")
        (return 1))
      unit)
    (while (< index count)
      (unless
        (with-scratch
          (run-row
            (words.get (& lines) index "")
            tools
            (cfg windows (words.get (& _artifacts) index "") "")))
        (return 1))
      (set! index (+ index 1)))
    (if (and
      (> count 0)
      (proc.write-text!
        count-path
        (str_cat.str-cat (string.int->string count) "\n")))
      0
      1)))