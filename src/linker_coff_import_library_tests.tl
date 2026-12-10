;; Import libraries (#7127) against the llvm-dlltool library for the same DEF
;; file (tests/fixtures/coff_import_library_amd64/README.md). LLVM writes the
;; DEF ordinal into a named import's hint; this writer uses the name-table
;; position, so those two bytes per named short member are the only difference.
(import linker_coff_export_row as export_row)
(import compiler_archive as archives)
(import compiler_assemble_windows_x64 as coff_asm)
(import compiler_backend_state as target)
(import compiler_object_archive as summary)
(import linker_archive_core as ar)
(import linker_coff_import_library as implib)
(import linker_coff_import_member_writer as imports)
(import linker_coff_library_reader as mslib)
(import stdlib.byte_buf)
(import stdlib.io)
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
(define (example) : (__tl_dyn-array export_row.CoffExport)
  (__tl_make-array
    (export_row.CoffExport "Func" "Func" 1 0 false)
    (export_row.CoffExport "Data" "Data" 2 1 false)
    (export_row.CoffExport "Ord" "" 7 0 false)
    (export_row.CoffExport "Alias" "Alias" 4 0 false)
    (export_row.CoffExport "Hidden" "Hidden" 5 0 true)
    (export_row.CoffExport "Const" "Const" 6 2 false)))

(define (written [exports : (& e (__tl_dyn-array export_row.CoffExport))]) : String
  (match (implib.write "example.dll" exports)
    [(Ok bytes) bytes]
    [(Err why) (cat.str-cat "error: " why)]))

(define (rejects
  [exports : (__tl_dyn-array export_row.CoffExport)]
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

(define (wide [count : i64]) : (__tl_dyn-array export_row.CoffExport)
  (let
    [rows (__tl_make-array export_row.CoffExport count)]
    (for [i (iterator.range 0 count)]
      (let
        [name (cat.str-cat "Export_" (string.int->string (- count i)))]
        (set!
          (array-ref rows i)
          (export_row.CoffExport
            (string.copy (& name))
            name
            (+ i 1)
            (% i 3)
            (= (% i 13) 0)))))
    rows))

;; Code-only exports `Export_1` .. `Export_<count>`; each table is a prefix of
;; the next, so admission is monotone in the count.
(define (code-only [count : i64]) : (__tl_dyn-array export_row.CoffExport)
  (let
    [rows (__tl_make-array export_row.CoffExport count)]
    (for [i (iterator.range 0 count)]
      (let
        [name (cat.str-cat "Export_" (string.int->string (+ i 1)))]
        (set!
          (array-ref rows i)
          (export_row.CoffExport (string.copy (& name)) name (+ i 1) 0 false))))
    rows))

;; The largest library the import-library budget retains (#11281): the whole
;; u16 member space, every index symbol, the longest DLL basename and the
;; shared index-name budget. One more retained byte is not admitted.
(define (worst-totals [long-retained : i64]) : archives.LayoutTotals
  (archives.LayoutTotals
    65535
    (+ imports.coff-import-max-name 1)
    long-retained
    0
    archives.import-library-max-symbols
    summary.max-name-bytes
    0))

;; A kernel32-sized table writes and reads back (every hint included).
;; Import libraries have their own budget, so the member writer's 65532
;; exports (the u16 member space) is the limit: a code-only table at it
;; encodes and reads back, and one more export is rejected by `validate`
;; before any member is built. The shared default budget admits neither.
(define (size-tests) : unit
  (match (implib.write "wide.dll" (& (wide 2000)))
    [(Ok bytes)
      (test.assert-true
        (> (string.string-length (& bytes)) 100000)
        "2000-export library")]
    [(Err why) (test.assert-true false why)])
  (let
    [limit imports.coff-import-max-exports]
    [table (code-only limit)]
    (test.assert-true
      (not (implib.fits? "wide.dll" (& table) (& (archives.default-limits))))
      "the shared default budget does not admit the largest table")
    (match (implib.write "wide.dll" (& table))
      [(Ok bytes)
        (match (mslib.read "wide.lib" (& bytes) (ar.ArchiveIdentity 0 0))
          [(Library library)
            (test.assert-i64-eq
              (array-length library.hints)
              (+ 3 (* 2 limit))
              "every index symbol of the largest table reads back")
            (test.assert-i64-eq
              (array-length library.directory.members)
              (+ limit 5)
              "both linker members, the support objects and every import")]
          [(Failed why) (test.assert-true false why)])]
      [(Err why) (test.assert-true false why)])
    (match (implib.write "wide.dll" (& (code-only (+ limit 1))))
      [(Ok _)
        (test.assert-true false "one export past the import library limit")]
      [(Err why)
        (test.assert-string-eq
          (& why)
          "export table exceeds import library limits"
          "import library limit diagnostic")]))
  (let
    [limits (archives.import-library-limits)]
    [fit (archives.long-name-retained imports.coff-import-max-name)]
    (test.assert-true
      (archives.admits? (& (worst-totals fit)) true (& limits))
      "the import-library budget retains the largest library")
    (test.assert-true
      (not (archives.admits? (& (worst-totals (+ fit 1))) true (& limits)))
      "one retained byte past the largest library")))

;; An ordinary object library keeps the shared budget (#11281): 40000
;; objects with two index symbols each need about 9.6 MiB of reader storage.
;; They read under the import-library budget but are not an import library,
;; so the reader rejects them as before.
(define (object-only-library) : String
  (let
    [obj : summary.Object
      (match (coff_asm.assemble-windows-x64-object
        ".text\n.globl f\nf: ret\n"
        true)
        [(Ok obj) obj]
        [(Err why) (io.panic why)])]
    [count : i64 40000]
    [rows (__tl_make-array summary.Member count)]
    (for [m (iterator.range 0 count)]
      (let
        [exports (summary.empty-summary)]
        [stem (cat.str-cat "f" (string.int->string m))]
        (for [i (iterator.range 0 2)]
          (match (summary.record-export!
            (&mut exports)
            (& (cat.str-cat (string.copy (& stem)) "_" (string.int->string i)))
            i)
            [(Ok) unit]
            [(Err why) (io.panic why)]))
        (set!
          (array-ref rows m)
          (summary.Member
            (cat.str-cat (string.copy (& stem)) ".obj")
            (target.CompilerBackendTarget.Windows)
            (summary.Object (string.copy (& obj.bytes)) exports)))))
    (match (archives.encode-import-library
      rows
      (archives.import-library-limits))
      [(Ok bytes) (byte_buf.to-string bytes)]
      [(Err why) (io.panic why)])))

(define (object-budget-tests) : unit
  (let
    [bytes (object-only-library)]
    [id (ar.ArchiveIdentity 0 0)]
    (match (mslib.attempt "objects.lib" (& bytes) id (archives.default-limits))
      [(Refused (OverBudget _)) unit]
      [_ (test.assert-true false "object library within the shared budget")])
    (match (mslib.attempt
      "objects.lib"
      (& bytes)
      id
      (archives.import-library-limits))
      [(Read _) unit]
      [(Refused _)
        (test.assert-true false "object library past the import-library budget")])
    (match (mslib.read "objects.lib" (& bytes) id)
      [(Library _)
        (test.assert-true
          false
          "object library admitted past the shared budget")]
      [(Failed why)
        (test.assert-true
          (string.contains (& why) "storage limit")
          (cat.str-cat "shared-budget diagnostic: " why))])))

(test coff-import-library-llvm-oracle (llvm-oracle-tests))

(test coff-import-library-rejections (rejection-tests))

(test coff-import-library-size (size-tests))

(test coff-import-library-object-budget (object-budget-tests))