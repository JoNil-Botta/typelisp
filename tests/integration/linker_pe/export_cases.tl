;; DLL exports through the public PE link (#7125, #7126). A clang AMD64
;; object, a `.def` file, a package C-ABI record and an `/EXPORT` directive
;; normalize into one table; `linker.link-with-exports` normalizes the same
;; sources, lays the export directory out in `.rdata`, marks the image
;; IMAGE_FILE_DLL and verifies it.
;; The directory read back in process matches the checked-in
;; `llvm-readobj --coff-exports` view of the same image
;; (fixtures/pe_exports_amd64/README.md), so no LLVM tool runs here. A
;; link-visible global no source names stays unexported, the bound table feeds
;; the import-library writer unchanged, a missing target names its origin, and
;; the bytes are identical across links and declaration order.
(import linker_coff_directive_reader as drectve)
(import linker_coff_import_library as implib)
(import linker_pe_def_reader as def)
(import linker_pe_export_policy as policy)
(import linker_pe_exports as ex)
(import linker_pe_exports_test_dump as dump)
(import linker_pe_static as linker)
(import linker_pe_manifest as mf)
(import linker_pe_base_reloc as reloc)
(import stdlib.byte_buf as buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector policy.PackageExport core) as packages)
(import (vector.vector drectve.CoffDirectiveRecord core) as records)

(include-bin object-bytes "fixtures/pe_exports_amd64/exports.bin")

(include-bin def-bytes "fixtures/pe_exports_amd64/exports.def")

(include-bin
  readobj-golden
  "fixtures/pe_exports_amd64/llvm-readobj-coff-exports.txt")

(define (owned [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    out))

(define (text-of [data : (& d (__tl_dyn-array u8))]) : String
  (buf.to-string (buf.from-array (owned data))))

(define (directive [payload : (& str)] [start : i64]) : drectve.CoffDirectiveRecord
  (drectve.CoffDirectiveRecord
    "exports.obj"
    4
    start
    (+ start 8 (string.string-length payload))
    (cat.str-cat "/EXPORT:" (string.copy payload))
    (drectve.CoffDirective.Export (string.copy payload))))

;; The fixture's sources; `reversed?` lists the directives the other way round.
(define (fixture-sources [def-text : (& str)] [reversed? : bool]) : policy.ExportSources
  (let
    [s (policy.sources "")]
    [data (buf.to-array (buf.from-string (string.copy def-text)))]
    (match (def.read "exports.def" (& data) (& (def.default-limits)))
      [(Ok file)
        (set! s.has-def true)
        (set! s.def file)]
      [(Err e) (test.assert-true false (string.copy (& e.message)))])
    (packages.push-ref!
      (&mut s.package)
      (policy.PackageExport "version" "version" ex.const-kind "pkg/ffi.tl" 4 1))
    (if reversed?
      (begin
        (records.push-ref! (&mut s.directives) (directive "alias=alpha" 30))
        (records.push-ref! (&mut s.directives) (directive "beta=beta_impl" 0)))
      (begin
        (records.push-ref! (&mut s.directives) (directive "beta=beta_impl" 0))
        (records.push-ref! (&mut s.directives) (directive "alias=alpha" 30))))
    s))

(define (table-of [s : (& policy.ExportSources)]) : ex.ExportTable
  (match (policy.normalize s (& (policy.default-limits)))
    [(Ok table) table]
    [(Err diags)
      (test.assert-true false (ex.messages (& diags)))
      (ex.empty)]))

(defenum Outcome
  (Image String)
  (Failure String))

(define (link-rebased
  [object : (& str)]
  [rebase : reloc.Rebase]
  [sources : policy.ExportSources]
  [dll? : bool]
  [table : (&mut ex.ExportTable)]) : Outcome
  (match (linker.link-with-exports
    object
    (& (process.args-empty))
    (& (mf.none))
    0
    false
    rebase
    sources
    dll?
    table).result
    [(Linked image) (Image (buf.to-string image.bytes))]
    [(NeedsHost why) (Failure why)]
    [(Failed failure) (Failure (string.copy (& failure.message)))]))

(define (link-object
  [object : (& str)]
  [sources : policy.ExportSources]
  [table : (&mut ex.ExportTable)]) : Outcome
  (link-rebased object (reloc.Fixed) sources true table))

(define (image-tests [dir : (& str)]) : unit
  (let
    [object (cat.str-cat (string.copy dir) "/exports.obj")]
    [object-data (buf.from-array (owned (& object-bytes)))]
    [def-text (text-of (& def-bytes))]
    [table (table-of (& (fixture-sources (& def-text) false)))]
    [again (table-of (& (fixture-sources (& def-text) true)))]
    [bound (ex.empty)]
    (io.write-file (& object) (buf.as-bytes (& object-data)))
    (test.assert-string-eq
      (& (dump.dump (& table) false))
      "dll sample.dll\n@1 alpha unspecified local `alpha`\n@2 alias unspecified local `alpha`\n@3 beta unspecified local `beta_impl`\n@4 fwd_name code forward `kernel32.HeapAlloc`\n@5 fwd_ord PRIVATE code forward `kernel32.#5`\n@6 version const local `version`\n@9 counter data local `counter`\n@12 hidden NONAME unspecified local `alpha`\n"
      "normalized fixture table")
    (test.assert-string-eq
      (& (dump.dump (& again) true))
      (& (dump.dump (& table) true))
      "declaration order does not change the table")
    (match (link-object
      (& object)
      (fixture-sources (& def-text) false)
      (&mut bound))
      [(Failure why) (test.assert-true false why)]
      [(Image bytes)
        (let
          [image (buf.to-array (buf.from-string (string.copy (& bytes))))]
          [written (buf.from-string (string.copy (& bytes)))]
          (io.write-file
            (& (cat.str-cat (string.copy dir) "/sample.dll"))
            (buf.as-bytes (& written)))
          (test.assert-string-eq
            (& (dump.dump (& bound) false))
            "dll sample.dll\n@1 alpha code local `alpha`\n@2 alias code local `alpha`\n@3 beta code local `beta_impl`\n@4 fwd_name code forward `kernel32.HeapAlloc`\n@5 fwd_ord PRIVATE code forward `kernel32.#5`\n@6 version const local `version`\n@9 counter data local `counter`\n@12 hidden NONAME code local `alpha`\n"
            "bound kinds")
          (test.assert-i64-eq
            (bit-and (cast (array-ref image 0x57) : i64) 0x20)
            0x20
            "IMAGE_FILE_DLL")
          (match (dump.read-view (& image))
            [(Ok view)
              (test.assert-string-eq
                (& (dump.readobj-dump (& view)))
                (& (text-of (& readobj-golden)))
                "llvm-readobj --coff-exports view")
              (for [s (& view.slots)]
                (test.assert-false
                  (string.eq (& s.name) "visible")
                  "a link-visible global stays private"))]
            [(Err why) (test.assert-true false why)])
          (match (link-object
            (& object)
            (fixture-sources (& def-text) true)
            (&mut again))
            [(Image second)
              (test.assert-true
                (string.eq (& second) (& bytes))
                "identical links give identical images")]
            [(Failure why) (test.assert-true false why)])
          ;; The bound table is the import library's contract as is.
          (match (implib.write (& bound.dll) (& (policy.rows (& bound))))
            [(Ok _) unit]
            [(Err why) (test.assert-true false why)]))])
    ;; A dynamically rebased DLL carries the same verified exports beside its
    ;; `.reloc` directory.
    (let
      [dynamic (ex.empty)]
      (match (link-rebased
        (& object)
        (reloc.Dynamic)
        (fixture-sources (& def-text) false)
        true
        (&mut dynamic))
        [(Image bytes)
          (let
            [image (buf.to-array (buf.from-string bytes))]
            (match (dump.read-view (& image))
              [(Ok view)
                (test.assert-i64-eq
                  view.slots.len
                  12
                  "dynamic DLL address table")]
              [(Err why) (test.assert-true false why)]))]
        [(Failure why) (test.assert-true false why)]))
    ;; An executable link with no export source has no export directory and
    ;; no DLL flag.
    (match (link-rebased
      (& object)
      (reloc.Fixed)
      (policy.sources "sample.exe")
      false
      (&mut (ex.empty)))
      [(Image bytes)
        (let
          [image (buf.to-array (buf.from-string bytes))]
          (test.assert-i64-eq
            (bit-and (cast (array-ref image 0x57) : i64) 0x20)
            0
            "executable")
          (match (dump.read-view (& image))
            [(Ok view) (test.assert-false view.present "no export directory")]
            [(Err why) (test.assert-true false why)]))]
      [(Failure why) (test.assert-true false why)])
    (let
      [missing
        (fixture-sources
          "LIBRARY sample\nEXPORTS\n  alpha\n  ghost = nowhere\n"
          false)]
      [wrong (fixture-sources "LIBRARY sample\nEXPORTS\n  alpha DATA\n" false)]
      [out (ex.empty)]
      (match (link-object (& object) missing (&mut out))
        [(Failure why)
          (test.assert-string-eq
            (& why)
            "export `ghost` (exports.def:4:3): target `nowhere` is not defined"
            "missing target names its origin")]
        [(Image _) (test.assert-true false "missing export target linked")])
      (match (link-object (& object) wrong (&mut out))
        [(Failure why)
          (test.assert-string-eq
            (& why)
            "export `alpha` (exports.def:3:3): data export target `alpha` is code"
            "DATA on a code target")]
        [(Image _) (test.assert-true false "DATA export of code linked")]))
    (fs.remove-file-status (& object))
    unit))

(define (main) : i64
  (match (fs.try-create-temp-dir-in "target" "linker-pe-exports")
    [(ErrIoString _) 2]
    [(OkIoString dir)
      (image-tests (& dir))
      (fs.remove-file-status
        (& (cat.str-cat (string.copy (& dir)) "/sample.dll")))
      (fs.remove-dir-status (& dir))
      42]))