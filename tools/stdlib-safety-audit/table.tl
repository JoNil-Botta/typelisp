(import stdlib.byte_buf)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as index)
(import (vector.vector String) as strings)

(define (split [input : (& input str)] [separator : u8]) : strings.Vec
  (let
    [out (strings.new)]
    [len (string.string-length input)]
    [start : i64 0]
    (while (< start len)
      (let
        [at (string.index-of-byte input start separator)]
        (when (< at 0) (set! at len))
        (strings.push-ref!
          (&mut out)
          (string.substring input start (- at start)))
        (set! start (+ at 1))))
    out))

(define (lookup [map : (& map index.Map)] [key : (& key str)]) : i64
  (index.lookup-value-or (index.get-borrowed map key) -1))

(define (lines [path : String]) : strings.Vec
  (let
    [text (byte_buf.to-string (io.read-file path))]
    (when
      (> (string.string-length (& text)) 8388608)
      (io.panic "proof-ledger: input exceeds byte cap"))
    (split (& text) (cast 10 : u8))))

(define (fields [line : (& line str)]) : strings.Vec
  (let
    [f (split line (cast 9 : u8))]
    [n (string.string-length line)]
    (when
      (and (> n 0) (= (string.string-ref line (- n 1)) '\t'))
      (strings.push-ref! (&mut f) ""))
    f))