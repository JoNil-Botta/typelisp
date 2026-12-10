;; coff-import-lib <exports.def> <out.lib>: write a deterministic Microsoft
;; AMD64 import library with linker_coff_import_library (#7127).
;;
;; STAND-IN until #11347: the DEF reader below accepts only the subset needed
;; to spell a final, normalized export table, and is replaced by
;; linker_pe_def_reader and linker_pe_export_policy there:
;;
;;   LIBRARY <dll basename>
;;   EXPORTS
;;     <name>[ = <internal>] @<ordinal> [NONAME] [DATA|CONSTANT] [PRIVATE]
;;
;; Every export needs an explicit ordinal; `;` starts a comment. The import
;; library exposes `<name>`; `<internal>` is the DLL's business and ignored.
(import linker_coff_export_row as export_row)
(import linker_coff_import_library as implib)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.vector)
(import (vector.vector String core) as words)
(import (vector.vector export_row.CoffExport core) as rows)

(define (fail [line : i64] [message : (& str)]) : unit
  (io.panic
    (cat.str-cat
      (cat.str-cat "coff-import-lib: line " (string.int->string line))
      (cat.str-cat ": " (string.copy message)))))

(define (space? [c : char]) : bool
  (or (= c ' ') (= c '\t') (= c '\r')))

;; Words of one line before any `;`; `=` is a word of its own.
(define (tokens [line : (& str)]) : words.Vec
  (let
    [out (words.new)]
    [i : i64 0]
    [n (string.string-length line)]
    (while (and (< i n) (!= (string.string-ref line i) ';'))
      (let
        [c (string.string-ref line i)]
        (cond
          [(space? c) (+= i 1)]
          [(= c '=')
            (words.push-ref! (&mut out) "=")
            (+= i 1)]
          [else
            (let
              [start i]
              (while (and
                (< i n)
                (not (space? (string.string-ref line i)))
                (!= (string.string-ref line i) '=')
                (!= (string.string-ref line i) ';'))
                (+= i 1))
              (words.push-ref!
                (&mut out)
                (string.substring line start (- i start))))])))
    out))

(define (export-row [w : (& w words.Vec)] [line : i64]) : export_row.CoffExport
  (let
    [name (string.copy (& (array-ref w.slots 0)))]
    [ordinal : i64 -1]
    [noname : bool false]
    [kind : i64 0]
    [private : bool false]
    [i : i64 1]
    (when
      (and (< i w.len) (string.eq (& (array-ref w.slots i)) "="))
      (when (>= (+ i 1) w.len) (fail line "missing internal name after ="))
      (when
        (and (< (+ i 1) w.len) (string.eq (& (array-ref w.slots (+ i 1))) "="))
        (fail line "EXPORTAS (==) is not supported"))
      (+= i 2))
    (while (< i w.len)
      (let
        [word (& (array-ref w.slots i))]
        (cond
          [(and
              (> (string.string-length word) 1)
              (= (string.string-ref word 0) '@'))
            (match (string.parse-i64
              (string.substring-view word 1 (- (string.string-length word) 1)))
              [(OkParseI64 v) (set! ordinal v)]
              [(ErrParseI64 _) (fail line "invalid ordinal")])]
          [(string.eq word "NONAME") (set! noname true)]
          [(string.eq word "DATA") (set! kind 1)]
          [(string.eq word "CONSTANT") (set! kind 2)]
          [(string.eq word "PRIVATE") (set! private true)]
          [else (fail line "unsupported export attribute")])
        (+= i 1)))
    (when (< ordinal 0) (fail line "every export needs an explicit @ordinal"))
    (export_row.CoffExport
      (string.copy (& name))
      (if noname
        ""
        name)
      ordinal
      kind
      private)))

(define (main) : i64
  (when
    (!= (io.arg-count) 3)
    (io.print-error "usage: coff-import-lib <exports.def> <out.lib>")
    (return 2))
  (let
    [text (byte_buf.to-string (io.read-file (io.arg 1)))]
    [dll : String ""]
    [exports (rows.new)]
    [in-exports : bool false]
    [start : i64 0]
    [line : i64 0]
    [n (string.string-length (& text))]
    (while (< start n)
      (let
        [end (string.index-of-byte (& text) start (cast 10 : u8))]
        [stop
          (if (< end 0)
            n
            end)]
        [w (tokens (string.substring-view (& text) start (- stop start)))]
        (+= line 1)
        (set! start (+ stop 1))
        (when
          (> w.len 0)
          (let
            [head (& (array-ref w.slots 0))]
            (cond
              [(string.eq head "LIBRARY")
                (unless
                  (= w.len 2)
                  (fail line "LIBRARY takes one DLL basename"))
                (set! dll (string.copy (& (array-ref w.slots 1))))]
              [(string.eq head "EXPORTS")
                (unless
                  (= w.len 1)
                  (fail line "EXPORTS stands on its own line"))
                (set! in-exports true)]
              [in-exports
                (rows.push-ref! (&mut exports) (export-row (& w) line))]
              [else (fail line "unsupported DEF statement")])))))
    (when (= (string.string-length (& dll)) 0) (fail 0 "missing LIBRARY"))
    (let
      [table (__tl_make-array export_row.CoffExport exports.len)]
      (for [i (iterator.range 0 exports.len)]
        (set!
          (array-ref table i)
          (replace!
            (array-ref exports.slots i)
            (export_row.CoffExport "" "" 0 0 false))))
      (match (implib.write (& dll) (& table))
        [(Err why)
          (io.print-error (cat.str-cat "coff-import-lib: " why))
          2]
        [(Ok bytes)
          (io.write-file (& (io.arg 2)) (byte_buf.str-as-bytes (& bytes)))
          0]))))