;; Import libraries (#7127) against the llvm-dlltool library for the same DEF
;; file (tests/fixtures/coff_import_library_amd64/README.md). LLVM writes the
;; DEF ordinal into a named import's hint; this writer uses the name-table
;; position, so those two bytes per named short member are the only difference.
(import compiler_archive as archives)
(import linker_archive_core as ar)
(import linker_coff_import_library as implib)
(import linker_coff_library_reader as mslib)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.test)

(include-bin
  llvm-dlltool
  "../tests/fixtures/coff_import_library_amd64/llvm-dlltool.lib.in")

(define (text-of [data : (& d (__tl_dyn-array u8))]) : String
  (let
    [out (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    (byte_buf.to-string (byte_buf.from-array out))))

;; example.def: Func @1, Data @2 DATA, Ord @7 NONAME, Alias = Func @4,
;; Hidden @5 PRIVATE, Const @6 CONSTANT.
(define (example) : (__tl_dyn-array implib.CoffExport)
  (__tl_make-array
    (implib.CoffExport "Func" "Func" 1 0 false)
    (implib.CoffExport "Data" "Data" 2 1 false)
    (implib.CoffExport "Ord" "" 7 0 false)
    (implib.CoffExport "Alias" "Alias" 4 0 false)
    (implib.CoffExport "Hidden" "Hidden" 5 0 true)
    (implib.CoffExport "Const" "Const" 6 2 false)))

(define (written [exports : (& e (__tl_dyn-array implib.CoffExport))]) : String
  (match (implib.write "example.dll" exports)
    [(Ok bytes) bytes]
    [(Err why) (cat.str-cat "error: " why)]))

(define (rejects
  [exports : (__tl_dyn-array implib.CoffExport)]
  [expected : (& str)]
  [label : (& str)]) : unit
  (match (implib.write "example.dll" (& exports))
    [(Ok _) (test.assert-true false (string.copy label))]
    [(Err why) (test.assert-string-eq (& why) expected (string.copy label))]))

;; Byte offsets of every short member's hint field, from the read-back
;; directory, with the hint this writer must have written there.
(define (hint-offsets [raw : (& r str)]) : (__tl_dyn-array i64)
  (match (mslib.read "example.lib" raw (ar.ArchiveIdentity 0 0))
    [(Failed _) (__tl_make-array i64 0)]
    [(Library library)
      (let
        [out (__tl_make-array i64 5)]
        [n : i64 0]
        [members (& library.directory.members)]
        (for [i (iterator.range 0 (array-length members))]
          (let
            [m (& (array-ref members i))]
            (when
              (and
                (not m.special)
                (=
                  (cast (string.string-ref raw (+ m.payload-offset 2)) : i64)
                  255)
                (< n 5))
              (set! (array-ref out n) (+ m.payload-offset 16))
              (+= n 1))))
        out)]))

(define (u16-at [raw : (& r str)] [at : i64]) : i64
  (+
    (cast (string.string-ref raw at) : i64)
    (* 256 (cast (string.string-ref raw (+ at 1)) : i64))))

(define (sorted [rows : (__tl_dyn-array String)]) : (__tl_dyn-array String)
  (for [i (iterator.range 1 (array-length rows))]
    (let
      [j i]
      (while (and
        (> j 0)
        (sort.string-less-borrowed?
          (& (array-ref rows j))
          (& (array-ref rows (- j 1)))))
        (let
          [low (replace! (array-ref rows (- j 1)) "")]
          (set! (array-ref rows (- j 1)) (replace! (array-ref rows j) low)))
        (-= j 1))))
  rows)

;; Physical member names and payloads (short-import hints zeroed), then the
;; sorted `target-ordinal name` index rows. Index member framing (LLVM pads
;; symbol tables inside the member, the owned writer after it) and per-member
;; index order are not compared.
(define (shape [raw : (& r str)]) : String
  (match (mslib.read "example.lib" raw (ar.ArchiveIdentity 0 0))
    [(Failed why) why]
    [(Library library)
      (let
        [out : String ""]
        [members (& library.directory.members)]
        [names (__tl_make-array String (array-length library.hints))]
        (for [i (iterator.range 0 (array-length members))]
          (let
            [m (& (array-ref members i))]
            [name (& (array-ref library.members i))]
            (unless
              m.special
              (let
                [payload
                  (byte_buf.from-bytes-range
                    (byte_buf.str-as-bytes raw)
                    m.payload-offset
                    m.payload-size)]
                [bytes (byte_buf.to-array payload)]
                (match (mslib.classify
                  (& bytes)
                  (ar.clone-archive-member-id (& m.id)))
                  [(ShortImport _)
                    (set! (array-ref bytes 16) (cast 0 : u8))
                    (set! (array-ref bytes 17) (cast 0 : u8))]
                  [_ unit])
                (set!
                  out
                  (cat.str-cat
                    out
                    (cat.str-cat
                      (cat.str-cat
                        (string.substring raw name.name-offset name.name-size)
                        "\t")
                      (cat.str-cat
                        (byte_buf.to-string (byte_buf.from-array bytes))
                        "\n"))))))))
        (for [i (iterator.range 0 (array-length library.hints))]
          (let
            [h (& (array-ref library.hints i))]
            (set!
              (array-ref names i)
              (cat.str-cat
                (cat.str-cat (string.int->string h.target.ordinal) " ")
                (string.substring raw h.name-offset h.name-size)))))
        (let
          [rows (sorted names)]
          (for [i (iterator.range 0 (array-length rows))]
            (set!
              out
              (cat.str-cat
                out
                (cat.str-cat (string.copy (& (array-ref rows i))) "\n")))))
        out)]))

(define (llvm-oracle-tests) : unit
  (let
    [exports (example)]
    [ours (written (& exports))]
    [llvm (text-of (& llvm-dlltool))]
    [offsets (hint-offsets (& ours))]
    [llvm-offsets (hint-offsets (& llvm))]
    ;; Func 3, Data 2, Ord (ordinal 7), Alias 0, Const 1: positions in the
    ;; sorted table Alias, Const, Data, Func, Hidden. LLVM writes the DEF
    ;; ordinals 1, 2, 7, 4 and 6.
    [hints : (Array i64 5) (array 3 2 7 0 1)]
    [llvm-hints : (Array i64 5) (array 1 2 7 4 6)]
    (test.assert-i64-eq (array-length offsets) 5 "five short members")
    (test.assert-i64-eq (array-length llvm-offsets) 5 "five llvm short members")
    (for [i (iterator.range 0 5)]
      (test.assert-i64-eq
        (u16-at (& ours) (array-ref offsets i))
        (array-ref hints i)
        "written hint")
      (test.assert-i64-eq
        (u16-at (& llvm) (array-ref llvm-offsets i))
        (array-ref llvm-hints i)
        "llvm hint"))
    (test.assert-true
      (> (string.string-length (& (shape (& ours)))) 1000)
      "readable shape")
    (test.assert-string-eq
      (& (shape (& ours)))
      (& (shape (& llvm)))
      "members and index match llvm-dlltool")
    (test.assert-string-eq
      (& ours)
      (& (written (& exports)))
      "deterministic bytes")))

(define (rejection-tests) : unit
  (let
    [rows (example)]
    (set! (array-ref rows 2).ordinal 1)
    (rejects rows "export 2: duplicate ordinal" "duplicate ordinal"))
  (let
    [rows (example)]
    (set! (array-ref rows 3).public-name (string.copy "Func"))
    (rejects rows "export 3: duplicate public name" "duplicate public name"))
  (let
    [rows (example)]
    (set! (array-ref rows 3).emitted-name (string.copy "Func"))
    (rejects rows "export 3: duplicate emitted name" "duplicate emitted name"))
  (let
    [rows (example)]
    (set! (array-ref rows 0).ordinal 0)
    (rejects rows "export 0: invalid ordinal" "ordinal zero"))
  (let
    [rows (example)]
    (set! (array-ref rows 1).kind 3)
    (rejects rows "export 1: invalid kind" "unknown kind"))
  (let
    [rows (example)]
    (set! (array-ref rows 0).emitted-name (string.copy "Other"))
    (rejects
      rows
      "unsupported IMPORT_NAME_EXPORTAS"
      "emitted name no mode reproduces"))
  (match (implib.write "bad/name.dll" (& (example)))
    [(Ok _) (test.assert-true false "DLL basename with a separator")]
    [(Err why)
      (test.assert-string-eq (& why) "invalid DLL basename" "DLL basename")]))

(define (wide [count : i64]) : (__tl_dyn-array implib.CoffExport)
  (let
    [rows (__tl_make-array implib.CoffExport count)]
    (for [i (iterator.range 0 count)]
      (let
        [name (cat.str-cat "Export_" (string.int->string (- count i)))]
        (set!
          (array-ref rows i)
          (implib.CoffExport
            (string.copy (& name))
            name
            (+ i 1)
            (% i 3)
            (= (% i 13) 0)))))
    rows))

;; Code-only exports `Export_1` .. `Export_<count>`; each table is a prefix of
;; the next, so admission is monotone in the count.
(define (code-only [count : i64]) : (__tl_dyn-array implib.CoffExport)
  (let
    [rows (__tl_make-array implib.CoffExport count)]
    (for [i (iterator.range 0 count)]
      (let
        [name (cat.str-cat "Export_" (string.int->string (+ i 1)))]
        (set!
          (array-ref rows i)
          (implib.CoffExport (string.copy (& name)) name (+ i 1) 0 false))))
    rows))

;; The largest code-only table admitted under `limits`. 65533 exports exceed
;; the u16 member space under any limits.
(define (largest-admitted [limits : (& ar.ArchiveLimits)]) : i64
  (let
    [lo : i64 0]
    [hi : i64 65533]
    (while (> (- hi lo) 1)
      (let
        [mid (/ (+ lo hi) 2)]
        (if (implib.fits? "wide.dll" (& (code-only mid)) limits)
          (set! lo mid)
          (set! hi mid))))
    lo))

;; A kernel32-sized table writes and reads back (every hint included). The
;; largest table the archive limits admit encodes and reads back; one more
;; export is rejected by `validate` before any member is built.
(define (size-tests) : unit
  (match (implib.write "wide.dll" (& (wide 2000)))
    [(Ok bytes)
      (test.assert-true
        (> (string.string-length (& bytes)) 100000)
        "2000-export library")]
    [(Err why) (test.assert-true false why)])
  (let
    [limits (archives.default-limits)]
    [largest (largest-admitted (& limits))]
    (test.assert-true
      (> largest 2000)
      "default limits admit a kernel32-sized table")
    (match (implib.write "wide.dll" (& (code-only largest)))
      [(Ok _) unit]
      [(Err why) (test.assert-true false why)])
    (match (implib.write "wide.dll" (& (code-only (+ largest 1))))
      [(Ok _) (test.assert-true false "one export past the archive limits")]
      [(Err why)
        (test.assert-string-eq
          (& why)
          "export table exceeds import library limits"
          "archive limit diagnostic")])))

(test coff-import-library-llvm-oracle (llvm-oracle-tests))

(test coff-import-library-rejections (rejection-tests))

(test coff-import-library-size (size-tests))