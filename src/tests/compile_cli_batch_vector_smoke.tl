;; compile_cli_batch_vector_smoke.tl - Batch-entry generated-vector regression.
(import stdlib.string)
(import stdlib.vector)
(import stdlib.io)
(import stdlib.byte_buf)
(import (vector.vector String) as cli_svec)
(import compile_cli_core)

(define (compile-cli-batch-vector-entry-at?
  [entries : (& entries cli_svec.Vec)]
  [index : i64]
  [input-path : String]
  [output-path : String]
  [object-path : String]) : bool
  (let
    [slot : i64 (* index 3)]
    (and
      (string.eq (cli_svec.get entries slot "") input-path)
      (string.eq (cli_svec.get entries (+ slot 1) "") output-path)
      (string.eq (cli_svec.get entries (+ slot 2) "") object-path))))

(define (compile-cli-batch-vector-growth-order-ok?) : bool
  (let
    [source : String
      "a.tl|a.s\n\nb.tl|b.o|b.s\r\nc.tl|c.s\nd.tl|d.s\r\ne.tl|e.s\nf.tl|f.o|f.s"]
    [source-length : i64 (string.string-length source)]
    ;; Each parsed batch entry occupies an adjacent input/assembly/object slots.
    [entries : cli_svec.Vec (cli_svec.new)]
    [status : i64
      (compile_cli_core.compile-cli-batch-parse-entries-into!
        source
        0
        1
        source-length
        (&mut entries))]
    [empty : cli_svec.Vec (cli_svec.new)]
    [empty-status : i64
      (compile_cli_core.compile-cli-batch-parse-entries-into!
        ""
        0
        1
        0
        (&mut empty))]
    (and
      (= status 0)
      (= (cli_svec.len (& entries)) 18)
      (>= (cli_svec.capacity (& entries)) 18)
      (compile-cli-batch-vector-entry-at? (& entries) 0 "a.tl" "a.s" "")
      (compile-cli-batch-vector-entry-at? (& entries) 1 "b.tl" "b.s" "b.o")
      (compile-cli-batch-vector-entry-at? (& entries) 2 "c.tl" "c.s" "")
      (compile-cli-batch-vector-entry-at? (& entries) 3 "d.tl" "d.s" "")
      (compile-cli-batch-vector-entry-at? (& entries) 4 "e.tl" "e.s" "")
      (compile-cli-batch-vector-entry-at? (& entries) 5 "f.tl" "f.s" "f.o")
      (= empty-status 0)
      (= (cli_svec.len (& empty)) 0))))

(define (compile-cli-batch-vector-rejects? [text : (& str)]) : bool
  (let
    [entries : cli_svec.Vec (cli_svec.new)]
    [status : i64
      (compile_cli_core.compile-cli-batch-parse-entries-into!
        text
        0
        1
        (string.string-length text)
        (&mut entries))]
    (and (= status 1) (= (cli_svec.len (& entries)) 0))))

(define (compile-cli-windows-batch-entry-at?
  [entries : (& entries cli_svec.Vec)]
  [index : i64]
  [input-path : String]
  [object-path : String]
  [assembly-path : String]
  [mode : String]) : bool
  (let
    [slot : i64 (* index 4)]
    (and
      (string.eq (cli_svec.get entries slot "") input-path)
      (string.eq (cli_svec.get entries (+ slot 1) "") object-path)
      (string.eq (cli_svec.get entries (+ slot 2) "") assembly-path)
      (string.eq (cli_svec.get entries (+ slot 3) "") mode))))

(define (compile-cli-windows-batch-vector-contract-ok?) : bool
  (let
    [source : String
      "auto.tl|auto.obj|auto.s\r\nforced.tl|forced.obj|forced.s|force-assembly"]
    [entries : cli_svec.Vec (cli_svec.new)]
    [status : i64
      (compile_cli_core.compile-cli-windows-batch-parse-entries-into!
        source
        0
        1
        (string.string-length source)
        (&mut entries))]
    [results : cli_svec.Vec (cli_svec.new)]
    (cli_svec.push-ref! (&mut results) "auto.tl")
    (cli_svec.push-ref! (&mut results) "coff-object")
    (cli_svec.push-ref! (&mut results) "auto.obj")
    (cli_svec.push-ref! (&mut results) "none")
    (cli_svec.push-ref! (&mut results) "none")
    (cli_svec.push-ref! (&mut results) "forced.tl")
    (cli_svec.push-ref! (&mut results) "assembly")
    (cli_svec.push-ref! (&mut results) "forced.s")
    (cli_svec.push-ref! (&mut results) "forced-assembly")
    (cli_svec.push-ref! (&mut results) "stdlib-archive")
    (and
      (= status 0)
      (= (cli_svec.len (& entries)) 8)
      (compile-cli-windows-batch-entry-at?
        (& entries)
        0
        "auto.tl"
        "auto.obj"
        "auto.s"
        "auto")
      (compile-cli-windows-batch-entry-at?
        (& entries)
        1
        "forced.tl"
        "forced.obj"
        "forced.s"
        "force-assembly")
      (string.eq
        (compile_cli_core.compile-cli-windows-batch-result-plan (& results))
        "auto.tl|coff-object|auto.obj|none|none\nforced.tl|assembly|forced.s|forced-assembly|stdlib-archive\n"))))

(test
  compile-cli-batch-entry-generated-vector-growth-order
  (unless
    (compile-cli-batch-vector-growth-order-ok?)
    (io.panic "compile: batch entry generated vector growth/order smoke failed")))

(test
  compile-cli-batch-entry-rejects-invalid-fields
  (let
    [path-prefix : byte_buf.ByteBuf (byte_buf.from-string "src.tl|asm.s")]
    [with-nul : byte_buf.ByteBuf (byte_buf.push path-prefix (cast 0 : u8))]
    [nul-row : String
      (byte_buf.to-string (byte_buf.append-string with-nul "suffix"))]
    (unless
      (and
        (compile-cli-batch-vector-rejects? "src.tl|obj.o|asm.s|extra")
        (compile-cli-batch-vector-rejects? "src.tl||asm.s")
        (compile-cli-batch-vector-rejects? "src.tl|obj.o|")
        (compile-cli-batch-vector-rejects? (& nul-row)))
      (io.panic "compile: invalid batch entry accepted"))))

(test
  compile-cli-windows-batch-plan-contract
  (unless
    (compile-cli-windows-batch-vector-contract-ok?)
    (io.panic "compile: Windows batch plan contract smoke failed")))