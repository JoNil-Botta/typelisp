(import compiler_archive as archive)
(import compiler_assemble_linux_x64 as elf_asm)
(import compiler_assemble_windows_x64 as coff_asm)
(import compiler_backend_state as target)
(import compiler_object as object)
(import compiler_object_archive as summary)
(import linker_archive_core as core)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(define (make-member
  [format : target.CompilerBackendTarget]
  [name : String]
  [bytes : String]
  [symbol : (& str)]
  [other : (& str)]) : summary.Member
  (let
    [exports (summary.empty-summary)]
    (unless
      (string.eq symbol "")
      (match (summary.record-export! (&mut exports) symbol 0)
        [(Ok) unit]
        [(Err _) (test.assert-true false "valid first export")]))
    (unless
      (string.eq other "")
      (match (summary.record-export! (&mut exports) other 1)
        [(Ok) unit]
        [(Err _) (test.assert-true false "valid second export")]))
    (summary.Member name format (summary.Object bytes exports))))

(define (fixture [format : target.CompilerBackendTarget]) : (__tl_dyn-array
    summary.Member)
  (__tl_make-array
    (make-member format "123456789012345" "abc" "z" "a")
    (make-member format "1234567890123456" "de" "a" "")
    (make-member format "1234567890123456" "" "" "")))

(define (encode
  [rows : (__tl_dyn-array summary.Member)]
  [format : target.CompilerBackendTarget]) : String
  (match (archive.encode rows format (archive.default-limits))
    [(Ok bytes) (buf.to-string bytes)]
    [(Err _)
      (test.assert-true false "encode canonical fixture")
      ""]))

(define (bytes-match?
  [data : (& str)]
  [offset : i64]
  [expected : (& (Slice i64))]) : bool
  (for [i (iterator.range 0 (length expected))]
    (unless
      (=
        (cast (string.string-ref data (+ offset i)) : i64)
        (array-ref expected i))
      (return false)))
  true)

(define (assert-round-trip
  [format : target.CompilerBackendTarget]
  [windows? : bool]) : unit
  (let
    [data (encode (fixture format) format)]
    [members (fixture format)]
    [view (slice-view members 0 3)]
    [identity (core.ArchiveIdentity 37 91)]
    [limits (archive.default-limits)]
    [repeat (encode (fixture format) format)]
    [first-count : (Array i64 4) (array 0 0 0 3)]
    [first-names : (Array i64 6) (array 122 0 97 0 97 0)]
    [second-indices : (Array i64 6) (array 1 0 2 0 1 0)]
    [second-names : (Array i64 6) (array 97 0 97 0 122 0)]
    (test.assert-true
      (string.eq (& data) (& repeat))
      "independent plans encode identically")
    (test.assert-true
      (string.is-string-prefix-at (& data) "/               " 8)
      "first linker directory")
    (test.assert-true
      (bytes-match? (& data) 68 (& first-count))
      "big endian index count")
    (test.assert-true
      (bytes-match? (& data) 84 (& first-names))
      "member ordered symbol names")
    (when
      windows?
      (test.assert-true
        (bytes-match? (& data) 170 (& second-indices))
        "1-based member indices preserve ties")
      (test.assert-true
        (bytes-match? (& data) 176 (& second-names))
        "second index lexical order"))
    (match (archive.decode (& data) view format identity limits)
      [(ScanFailed _) (test.assert-true false "strict archive round trip")]
      [(Scanned directory)
        (let
          [index : i64
            (if windows?
              3
              2)]
          [ordinary (& (array-ref directory.members index))]
          (test.assert-i64-eq
            (array-length directory.members)
            (+ index 3)
            "identities include both duplicate members")
          (test.assert-i64-eq ordinary.payload-size 3 "odd size")
          (test.assert-i64-eq
            (array-ref directory.members (+ index 2)).payload-size
            0
            "empty payload")
          (test.assert-true
            (string.is-string-prefix-at
              (& data)
              "abc\n"
              ordinary.payload-offset)
            "canonical odd-size padding"))])
    (for [i (iterator.range 0 (string.string-length (& data)))]
      (let
        [prefix (string.substring (& data) 0 i)]
        (match (archive.decode (& prefix) view format identity limits)
          [(ScanFailed _) unit]
          [(Scanned _)
            (test.assert-true false "every strict prefix is truncated")])))
    (let
      [bad (buf.from-bytes (buf.str-as-bytes (& data)))]
      (set! bad (buf.set! bad 73 (cast 1 : u8)))
      (let
        [data (buf.to-string bad)]
        (match (archive.decode (& data) view format identity limits)
          [(ScanFailed failure)
            (test.assert-i64-eq
              failure.offset
              73
              "reports the first mismatching index byte")]
          [(Scanned _) (test.assert-true false "bad directory target rejected")])))))

(test
  owned-gnu-archive
  (assert-round-trip (target.CompilerBackendTarget.Linux) false))

(test
  owned-coff-archive
  (assert-round-trip (target.CompilerBackendTarget.Windows) true))

(test
  archive-empty-and-limits
  (let
    [linux
      (encode
        (__tl_make-array summary.Member 0)
        (target.CompilerBackendTarget.Linux))]
    [windows
      (encode
        (__tl_make-array summary.Member 0)
        (target.CompilerBackendTarget.Windows))]
    [limits (archive.default-limits)]
    (test.assert-true (string.eq (& linux) "!<arch>\n") "GNU empty archive")
    (test.assert-i64-eq
      (string.string-length (& windows))
      140
      "Microsoft empty indexes")
    (set! limits.max-index-entries 2)
    (match (archive.encode
      (fixture (target.CompilerBackendTarget.Windows))
      (target.CompilerBackendTarget.Windows)
      limits)
      [(Ok _) (test.assert-true false "reject index limit before output")]
      [(Err _) unit])))

(test
  duplicate-in-one-archive-member-is-invalid
  (let
    [format (target.CompilerBackendTarget.Linux)]
    [rows (__tl_make-array (make-member format "x.o" "" "a" "a"))]
    (match (archive.encode rows format (archive.default-limits))
      [(Ok _)
        (test.assert-true
          false
          "duplicate exports within one member are invalid")]
      [(Err message)
        (test.assert-true
          (string.eq
            (& message)
            "archive member 0: duplicate export at symbol ordinals 0 and 1")
          "duplicate error identifies the member and original ordinals")])))

(define (make-image [symbols : object.CompilerObjectSymbolBuilder]) : object.CompilerObjectImage
  (object.CompilerObjectImage
    (object.compiler-object-section-builder-finish
      (object.compiler-object-section-builder-with-capacity 0))
    (object.compiler-object-symbol-builder-finish symbols)
    (object.compiler-object-relocation-builder-finish
      (object.compiler-object-relocation-builder-new))))

(test
  owned-object-export-order
  (let
    [rows (object.compiler-object-symbol-builder-new)]
    (set!
      rows
      (object.compiler-object-symbol-builder-push
        rows
        (object.CompilerObjectSymbol.Symbol
          "private"
          (Local)
          (Section)
          (Some object.text-id))))
    (set!
      rows
      (object.compiler-object-symbol-builder-push
        rows
        (object.CompilerObjectSymbol.Symbol
          "z"
          (Export)
          (Function)
          (Some object.text-id))))
    (set!
      rows
      (object.compiler-object-symbol-builder-push
        rows
        (object.CompilerObjectSymbol.Symbol
          "undefined"
          (Extern)
          (Function)
          (No))))
    (set!
      rows
      (object.compiler-object-symbol-builder-push
        rows
        (object.CompilerObjectSymbol.Symbol
          "a"
          (Export)
          (Runtime)
          (Some object.text-id))))
    (match (summary.summarize (& (make-image rows)))
      [(Err _) (test.assert-true false "valid canonical symbol inventory")]
      [(Ok inventory)
        (test.assert-i64-eq inventory.symbols.len 2 "only defined externals")
        (test.assert-true
          (string.eq (& (array-ref inventory.symbols.slots 0).name) "z")
          "source order")
        (test.assert-i64-eq
          (array-ref inventory.symbols.slots 1).ordinal
          3
          "original image ordinal")])))

(test
  owned-object-duplicate-export
  (let
    [rows (object.compiler-object-symbol-builder-new)]
    (for [_i (iterator.range 0 2)]
      (set!
        rows
        (object.compiler-object-symbol-builder-push
          rows
          (object.CompilerObjectSymbol.Symbol
            "same"
            (Export)
            (Data)
            (Some object.data-id)))))
    (match (summary.summarize (& (make-image rows)))
      [(Ok _) (test.assert-true false "duplicate definition was admitted")]
      [(Err message)
        (test.assert-true
          (string.eq
            (& message)
            "duplicate archive export same at symbols 0 and 1")
          "duplicate ordinals are stable")])))

(test
  archive-object-binding-matrix
  (let
    [bindings : (Array object.CompilerObjectSymbolBinding 3)
      (array (Local) (Export) (Extern))]
    [kinds : (Array object.CompilerObjectSymbolKind 4)
      (array (Function) (Data) (Section) (Runtime))]
    [sections : (Array object.CompilerObjectMaybeSection 2)
      (array (No) (Some object.text-id))]
    (for [b (iterator.range 0 3)]
      (for [k (iterator.range 0 4)]
        (for [s (iterator.range 0 2)]
          (let
            [valid?
              (cond
                [(= b 0) (= s 1)]
                [(= b 1) (and (= s 1) (!= k 2))]
                [else (and (= s 0) (!= k 2))])]
            [input
              (object.compiler-object-symbol-builder-push
                (object.compiler-object-symbol-builder-new)
                (object.CompilerObjectSymbol.Symbol
                  "symbol"
                  (array-ref bindings b)
                  (array-ref kinds k)
                  (array-ref sections s)))]
            (match (summary.summarize (& (make-image input)))
              [(Ok facts)
                (test.assert-true valid? "accepted matrix row")
                (test.assert-i64-eq
                  facts.symbols.len
                  (if (= b 1)
                    1
                    0)
                  "indexed matrix row")]
              [(Err _) (test.assert-true (not valid?) "rejected matrix row")])))))))

(test
  archive-assembler-export-facts
  (let
    [linux
      (elf_asm.assemble-linux-x64-object
        ".text\n.globl probe\nprobe: ret\nlocal: ret\n.globl undefined\n"
        true)]
    [windows
      (coff_asm.assemble-windows-x64-object
        ".section .text,\"xr\",one_only,probe\n.globl probe\nprobe: ret\nlocal: ret\n.globl undefined\n"
        true)]
    (match linux
      [(Err _) (test.assert-true false "ELF fixture assembles")]
      [(Ok obj)
        (test.assert-i64-eq
          obj.exports.symbols.len
          1
          "ELF defined external count")
        (test.assert-true
          (string.eq (& (array-ref obj.exports.symbols.slots 0).name) "probe")
          "ELF symbol-table name")])
    (match windows
      [(Err _) (test.assert-true false "COFF fixture assembles")]
      [(Ok obj)
        (test.assert-i64-eq
          obj.exports.symbols.len
          1
          "COFF defined external count")
        (test.assert-true
          (string.eq (& (array-ref obj.exports.symbols.slots 0).name) "probe")
          "COFF COMDAT key appears in the archive index")])))

(define (main) : i64
  0)