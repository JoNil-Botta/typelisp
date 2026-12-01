(import compiler_load as load)
(import compiler_embedded_stdlib as embedded)
(import compiler_semantic_index as semantic)
(import source_text_core as source_text)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import sym_i64_env)
(import (vector.vector String) as roots)

(define (load-string? [path : (& str)]) : bool
  (match (load.compiler-load-file-with-paths-and-roots
    path
    (sym_i64_env.sym-i64-empty)
    (& (roots.new)))
    [(Ok _ _ _ _) true]
    [(Err _) false]))

(define (embedded-matches? [path : (& str)] [expected : (& str)]) : bool
  (match (load.compiler-load-canonical-source path)
    [(CanonicalEmbedded text) (string.eq text expected)]
    [_ false]))

(define (disk-matches? [path : (& str)] [expected : (& str)]) : bool
  (match (load.compiler-load-canonical-source path)
    [(CanonicalDisk text) (string.eq text expected)]
    [_ false]))

(define (projected-column?
  [source : (& str)]
  [line : i64]
  [column : i64]
  [start? : bool]
  [expected : i64]) : bool
  (let
    [ranges (embedded.compiler-embedded-stdlib-inline-test-ranges source)]
    [starts (source_text.source-text-line-starts source)]
    (=
      (semantic.compiler-semantic-canonical-column
        (& ranges)
        (& starts)
        source
        line
        column
        start?)
      expected)))

(define (projected-columns?) : bool
  (let
    [same-line : String
      "(cfg test (define foo : i64 0))(define witness : i64 1)"]
    [bare-cr : String
      "(cfg test (define foo : i64 \r0))(define witness : i64 1)"]
    [crlf : String
      "(cfg test (define foo : i64 \r\n0))(define witness : i64 1)"]
    [adjacent : String
      "(define first : i64 0)(cfg test (define foo : i64 0))(cfg test (define bar : i64 0))(define last : i64 1)"]
    (and
      (projected-column? (& same-line) 1 1 true 32)
      (projected-column? (& bare-cr) 1 2 true 33)
      (projected-column? (& crlf) 2 1 true 4)
      (projected-column? (& adjacent) 1 23 false 23)
      (projected-column? (& adjacent) 1 23 true 85))))

(define (main) : i64
  (unless (projected-columns?) (return 8))
  (let
    [slash : String "stdlib/string.tl"]
    [backslash : String "stdlib\\string.tl"]
    (unless (load-string? (& backslash)) (return 1))
    (let
      [canonical : String
        (match (load.compiler-load-canonical-source (& backslash))
          [(CanonicalEmbedded text) text]
          [_ (return 2)])]
      (unless (embedded-matches? (& slash) (& canonical)) (return 3))
      (load.compiler-load-session-fresh-reset!)
      (match (load.compiler-load-canonical-source (& backslash))
        [(CanonicalUnavailable _) unit]
        [_ (return 4)])
      (unless (load-string? (& slash)) (return 5))
      (let
        [replacement : String
          ";: Local disk witness.\n(define replacement : i64 123)\n"]
        [bytes : byte_buf.ByteBuf
          (byte_buf.from-string (string.copy (& replacement)))]
        (io.write-file (string.copy (& slash)) (byte_buf.as-bytes (& bytes)))
        (unless
          (and
            (embedded-matches? (& slash) (& canonical))
            (embedded-matches? (& backslash) (& canonical)))
          (return 6))
        (load.compiler-load-session-fresh-reset!)
        (if (and
          (load-string? (& slash))
          (disk-matches? (& slash) (& replacement))
          (disk-matches? (& backslash) (& replacement)))
          42
          7)))))