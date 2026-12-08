(import compiler_archive as archive)
(import compiler_assemble_linux_x64 as elf_asm)
(import compiler_assemble_windows_x64 as coff_asm)
(import compiler_backend_state as target)
(import compiler_object_archive as summary)
(import linker_ar_dialect_reader as ar)
(import linker_archive_core as core)
(import linker_coff_import_member_writer as short_import)
(import linker_coff_object_reader_tests as coff_fixture)
(import linker_pe_imports as imports)
(import linker_pe_input as input)
(import linker_pe_resolve as pe)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.test)
(import stdlib.vector)
(import (vector.vector pe.Library core) as libraries)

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

(define (assert-header-diagnostic
  [data : (& str)]
  [format : target.CompilerBackendTarget]
  [member : i64]
  [at : i64]
  [leading-zero? : bool]) : unit
  (let
    [bad (buf.from-bytes (buf.str-as-bytes data))]
    (set! bad (buf.set! bad at (cast '0' : u8)))
    (when leading-zero? (set! bad (buf.set! bad (+ at 1) (cast '3' : u8))))
    (let
      [mutated (buf.to-string bad)]
      (match (archive.decode
        (& mutated)
        format
        (core.ArchiveIdentity 37 91)
        (archive.default-limits))
        [(DecodeFailed error)
          (test.assert-true
            (match error.kind
              [(Container (BadNumeric)) true]
              [_ false])
            "strict header diagnostic kind")
          (test.assert-i64-eq
            error.member
            member
            "strict header physical member")
          (test.assert-i64-eq error.entry -1 "strict header has no index entry")
          (test.assert-i64-eq error.offset at "first noncanonical header byte")]
        [(Decoded _) (test.assert-true false "noncanonical header accepted")]))))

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
    (when
      windows?
      (test.assert-true
        (string.is-string-prefix-at
          (& data)
          "//                                              17        `\n"
          182)
        "Microsoft long-name header metadata is 32 spaces")
      (test.assert-true
        (and
          (string.is-string-prefix-at (& data) "1234567890123456" 242)
          (= (string.string-ref (& data) 258) '\0')
          (= (string.string-ref (& data) 259) '\n'))
        "Microsoft long-name NUL and odd member padding"))
    (match (archive.decode (& data) format identity limits)
      [(DecodeFailed _)
        (test.assert-true false "strict decode accepts independent bytes")]
      [(Decoded decoded)
        (test.assert-i64-eq
          (array-length decoded.members)
          3
          "logical member count")
        (test.assert-true
          (string.eq
            (archive.member-name (& decoded) (& (array-ref decoded.members 2)))
            "1234567890123456")
          "repeated long-name reference")
        (test.assert-true
          (string.eq
            (archive.member-payload
              (& decoded)
              (& (array-ref decoded.members 0)))
            "abc")
          "payload borrows the input")
        (let
          [hint (& (array-ref decoded.first 2))]
          (test.assert-true
            (string.eq (archive.export-name (& decoded) hint) "a")
            "first index name")
          (test.assert-i64-eq
            hint.target.ordinal
            (- (array-length decoded.directory.members) 2)
            "first index resolves a long-named member"))
        (when
          windows?
          (let
            [a (& (array-ref decoded.second 0))]
            [b (& (array-ref decoded.second 1))]
            (test.assert-true
              (string.eq (archive.export-name (& decoded) a) "a")
              "sorted index name")
            (test.assert-i64-eq
              a.target.ordinal
              3
              "first tie follows first-index order")
            (test.assert-i64-eq
              b.target.ordinal
              4
              "second tie selects the long member")))])
    (match (archive.verify-plan (& data) view format identity limits)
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
            "canonical odd-size padding")
          ;; All three fields still pass the ordinary numeric parser.
          (assert-header-diagnostic
            (& data)
            format
            index
            (+ ordinary.id.header-offset 42)
            false)
          (assert-header-diagnostic
            (& data)
            format
            index
            (+ ordinary.id.header-offset 48)
            true)
          (assert-header-diagnostic
            (& data)
            format
            (+ index 2)
            (+ (array-ref directory.members (+ index 2)).id.header-offset 49)
            false))])
    (for [i (iterator.range 0 (string.string-length (& data)))]
      (let
        [prefix (string.substring (& data) 0 i)]
        (match (archive.verify-plan (& prefix) view format identity limits)
          [(ScanFailed _) unit]
          [(Scanned _)
            (test.assert-true false "every strict prefix is truncated")])))
    (when
      windows?
      (let
        [bad (buf.from-bytes (buf.str-as-bytes (& data)))]
        (set! bad (buf.set! bad 170 (cast 2 : u8)))
        (let
          [mutated (buf.to-string bad)]
          (match (archive.decode (& mutated) format identity limits)
            [(DecodeFailed failure)
              (test.assert-i64-eq failure.member 1 "second linker member")
              (test.assert-i64-eq failure.entry 0 "second index entry")
              (test.assert-i64-eq
                failure.offset
                170
                "second index disagrees with first")]
            [(Decoded _)
              (test.assert-true
                false
                "standalone reader rejects inconsistent indexes")]))))
    (let
      [bad (buf.from-bytes (buf.str-as-bytes (& data)))]
      (set! bad (buf.set! bad 73 (cast 1 : u8)))
      (let
        [data (buf.to-string bad)]
        (match (archive.decode (& data) format identity limits)
          [(DecodeFailed failure)
            (test.assert-i64-eq failure.member 0 "first linker member")
            (test.assert-i64-eq failure.entry 0 "first index entry")
            (test.assert-i64-eq failure.offset 72 "first index offset field")]
          [(Decoded _)
            (test.assert-true
              false
              "standalone reader rejects an invalid index offset")])
        (match (archive.verify-plan (& data) view format identity limits)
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
  owned-gnu-empty-index-rejects-producer-padding
  (let
    [format (target.CompilerBackendTarget.Linux)]
    [data (encode (__tl_make-array (make-member format "x.o" "" "" "")) format)]
    [extended
      (cat.str-cat
        (string.substring (& data) 0 56)
        "8"
        (string.substring (& data) 57 15)
        (buf.to-string (buf.from-array (__tl_make-array u8 4)))
        (string.substring (& data) 72 60))]
    [identity (core.ArchiveIdentity 37 91)]
    [limits (archive.default-limits)]
    (match (archive.decode (& data) format identity limits)
      [(Decoded _) unit]
      [_ (test.assert-true false "canonical four-byte index rejected")])
    (match (archive.decode (& extended) format identity limits)
      [(DecodeFailed error)
        (test.assert-true
          (match error.kind
            [(TrailingData) true]
            [_ false])
          "strict index tail")
        (test.assert-i64-eq error.member 0 "first index member")
        (test.assert-i64-eq error.offset 72 "first excess byte")]
      [_ (test.assert-true false "LLVM extension accepted as owned encoding")])))

(define (assert-second-symbol-error [data : (& str)] [offset : i64]) : unit
  (let
    [format (target.CompilerBackendTarget.Windows)]
    [expected
      (ar.diagnostic
        "deps/sample.lib"
        1
        0
        offset
        "invalid archive index size or mapping")]
    (match (archive.decode
      (& data)
      format
      (core.ArchiveIdentity 37 91)
      (archive.default-limits))
      [(DecodeFailed error)
        (test.assert-true
          (match error.kind
            [(IndexSize) true]
            [_ false])
          "strict second index error")
        (test.assert-i64-eq error.member 1 "second linker member")
        (test.assert-i64-eq error.entry 0 "second index entry")
        (test.assert-i64-eq error.offset offset "strict second index byte")]
      [_ (test.assert-true false "invalid owned second index accepted")])
    (match (pe.index! (&mut (pe.new)) "deps/sample.lib" data)
      [(Err message)
        (test.assert-true (string.eq (& message) (& expected)) message)]
      [_ (test.assert-true false "invalid ordinary second index accepted")])))

(test
  coff-second-index-symbol-byte-diagnostics
  (let
    [format (target.CompilerBackendTarget.Windows)]
    [data
      (encode
        (__tl_make-array (make-member format "me.obj" "" "name" ""))
        format)]
    ;; The symbol starts at 156. Test a late mismatch and the terminator.
    (for [offset (iterator.range 158 161)]
      (assert-second-symbol-error
        (&
          (buf.to-string
            (buf.set!
              (buf.from-bytes (buf.str-as-bytes (& data)))
              offset
              (cast 'X' : u8))))
        offset))
    ;; Move the following member and repair both index mappings. Its header
    ;; can continue the truncated symbol ("na" + "me"), outside the index.
    (for [i (iterator.range 0 2)]
      (let
        [end (- 160 (* 2 i))]
        [size (- end 142)]
        [short
          (cat.str-cat
            (string.substring (& data) 0 130)
            (string.int->string size)
            (string.substring (& data) 132 (- end 132))
            (string.substring (& data) 162 60))]
        [bytes (buf.from-string short)]
        (set! bytes (buf.set! bytes 75 (cast end : u8)))
        (set! bytes (buf.set! bytes 146 (cast end : u8)))
        (assert-second-symbol-error (& (buf.to-string bytes)) end)))))

(test
  owned-long-name-table-diagnostics
  (let
    [format (target.CompilerBackendTarget.Windows)]
    [data (encode (fixture format) format)]
    [empty
      (cat.str-cat
        (string.substring (& data) 0 230)
        "0 "
        (string.substring (& data) 232 10)
        (string.substring (& data) 260 (- (string.string-length (& data)) 260)))]
    [trailing
      (cat.str-cat
        (string.substring (& data) 0 230)
        "19"
        (string.substring (& data) 232 27)
        "x\0"
        (string.substring (& data) 259 (- (string.string-length (& data)) 259)))]
    [cases (array empty trailing)]
    (for [i (iterator.range 0 2)]
      (match (archive.decode
        (& (array-ref cases i))
        format
        (core.ArchiveIdentity 37 91)
        (archive.default-limits))
        [(DecodeFailed error)
          (test.assert-true
            (match error.kind
              [(EmptyLongNameTable) (= i 0)]
              [(UnusedLongNameData) (= i 1)]
              [_ false])
            "long-name table diagnostic kind")
          (test.assert-i64-eq error.member 2 "physical long-name table")
          (test.assert-i64-eq error.entry -1 "no index entry")
          (test.assert-i64-eq
            error.offset
            (+ 242 (* 17 i))
            "table payload byte")]
        [_ (test.assert-true false "invalid owned long-name table accepted")]))))

(test
  gnu-long-name-table-without-members
  (let
    [format (target.CompilerBackendTarget.Linux)]
    [data
      (encode
        (__tl_make-array (make-member format "1234567890123456" "" "" ""))
        format)]
    ;; Remove the empty ordinary member, leaving just the index and name table.
    [prefix
      (string.substring-view (& data) 0 (- (string.string-length (& data)) 60))]
    (match (archive.decode
      prefix
      format
      (core.ArchiveIdentity 37 91)
      (archive.default-limits))
      [(DecodeFailed error)
        (test.assert-true
          (match error.kind
            [(UnusedLongNameData) true]
            [_ false])
          "unused GNU long-name table")
        (test.assert-i64-eq error.member 1 "physical long-name table")
        (test.assert-i64-eq error.entry -1 "no index entry")
        (test.assert-i64-eq error.offset 132 "first unused name byte")]
      [_ (test.assert-true false "unused long-name table accepted")])))

(define (resolve-stale-hint
  [root : (& str)]
  [data : (& str)]
  [already-loaded : bool]) : graph.Status
  (let
    [g (graph.new)]
    [libs (pe.new)]
    [state (imports.new)]
    [inspect (pe.inspection false)]
    [path "deps/stale.lib"]
    [bytes (buf.to-array (buf.from-string (string.copy root)))]
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (try
      (pe.admit!
        (&mut g)
        (&mut libs.keys)
        (& libs.paths)
        (&mut inspect)
        (input.primary)
        bytes))
    (try (pe.index! (&mut libs) (& path) data))
    (libraries.push-ref! (&mut libs.files) (pe.Library path (string.copy data)))
    (when
      already-loaded
      (try
        (pe.extract!
          (&mut g)
          (&mut libs)
          (&mut state)
          (&mut inspect)
          (pe.SymbolHint 2 0 80))))
    (pe.select! (&mut g) (&mut libs) (&mut state) (&mut inspect))))

(test
  pe-stale-hint-diagnostics
  (match (coff_asm.assemble-windows-x64-object
    ".text\n.globl _tl_start\n_tl_start: call missing\nret\n"
    false)
    [(Err _) (test.assert-true false "assemble entry object")]
    [(Ok root)
      (match (coff_asm.assemble-windows-x64-object
        ".text\n.globl present\npresent: ret\n"
        false)
        [(Err _) (test.assert-true false "assemble archive object")]
        [(Ok object)
          (let
            [format (target.CompilerBackendTarget.Windows)]
            [data
              (encode
                (__tl_make-array
                  (make-member format "x.obj" object.bytes "present" "missing"))
                format)]
            (for [i (iterator.range 0 2)]
              (match (resolve-stale-hint (& root.bytes) (& data) (= i 1))
                [(Err message)
                  (test.assert-true
                    (string.eq
                      (& message)
                      "deps/stale.lib member 0 index entry 1 at byte 88: COFF archive index names missing definition")
                    message)]
                [(Ok) (test.assert-true false "stale index accepted")])))])]))

(test
  owned-archive-budget-boundaries
  (for [windows? (iterator.range 0 2)]
    (let
      [format
        (if (= windows? 1)
          (target.CompilerBackendTarget.Windows)
          (target.CompilerBackendTarget.Linux))]
      [data (encode (fixture format) format)]
      [identity (core.ArchiveIdentity 37 91)]
      (for [budget (iterator.range 0 2)]
        (let
          [lo : i64 0]
          [hi : i64 8192]
          (while (< lo hi)
            (let
              [limit (+ lo (/ (- hi lo) 2))]
              [limits (archive.default-limits)]
              (if (= budget 0)
                (set! limits.max-retained-bytes limit)
                (set! limits.max-work limit))
              (match (archive.decode (& data) format identity limits)
                [(Decoded _)
                  (match (archive.encode (fixture format) format limits)
                    [(Ok bytes)
                      (let
                        [result (buf.to-string bytes)]
                        (test.assert-true
                          (string.eq (& result) (& data))
                          "tight budget preserves archive bytes"))]
                    [(Err _)
                      (test.assert-true false "writer admits reader budget")])
                  (set! hi limit)]
                [(DecodeFailed _)
                  (match (archive.encode (fixture format) format limits)
                    [(Ok _)
                      (test.assert-true false "writer rejects reader budget")]
                    [(Err _) unit])
                  (set! lo (+ limit 1))])))
          (test.assert-true
            (and (> lo 0) (< lo 8192))
            "found scaled budget boundary"))))))

(test
  owned-archive-retains-export-name-bytes
  (let
    [buffer (buf.with-capacity 4096)]
    (for [_i (iterator.range 0 4096)]
      (set! buffer (buf.push buffer (cast 120 : u8))))
    (let
      [name (buf.to-string buffer)]
      (for [windows? (iterator.range 0 2)]
        (let
          [format
            (if (= windows? 1)
              (target.CompilerBackendTarget.Windows)
              (target.CompilerBackendTarget.Linux))]
          [rows (__tl_make-array (make-member format "x.o" "" (& name) ""))]
          [data (encode rows format)]
          [limits (archive.default-limits)]
          (set! limits.max-retained-bytes 1024)
          (match (archive.encode
            (__tl_make-array (make-member format "x.o" "" (& name) ""))
            format
            limits)
            [(Ok _) (test.assert-true false "charge copied export key")]
            [(Err _) unit])
          (match (archive.decode
            (& data)
            format
            (core.ArchiveIdentity 37 91)
            limits)
            [(Decoded _)
              (test.assert-true false "apply the shared export key budget")]
            [(DecodeFailed _) unit]))))))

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

;; A Windows member holding `payload`; the writer's member diagnostic, or "".
(define (windows-member-error [payload : String]) : String
  (let
    [format (target.CompilerBackendTarget.Windows)]
    (match (archive.encode
      (__tl_make-array (make-member format "x.obj" payload "" ""))
      format
      (archive.default-limits))
      [(Ok _) ""]
      [(Err message) message])))

(define (bytes->string [data : (__tl_dyn-array u8)]) : String
  (buf.to-string (buf.from-array data)))

(test
  archive-bigobj-member-is-an-object
  (match (coff_asm.assemble-windows-x64-object
    ".text\n.globl probe\nprobe: ret\n"
    true)
    [(Err _) (test.assert-true false "COFF fixture assembles")]
    [(Ok obj)
      (let
        [format (target.CompilerBackendTarget.Windows)]
        [big
          (bytes->string
            (coff_fixture.to-bigobj
              (& (buf.to-array (buf.from-string (string.copy (& obj.bytes)))))))]
        [data
          (encode
            (__tl_make-array
              (make-member format "x.obj" (string.copy (& big)) "probe" ""))
            format)]
        (match (archive.decode
          (& data)
          format
          (core.ArchiveIdentity 37 91)
          (archive.default-limits))
          [(Decoded decoded)
            (test.assert-i64-eq
              (array-length decoded.members)
              1
              "one bigobj member")
            (test.assert-true
              (string.eq
                (archive.member-payload
                  (& decoded)
                  (& (array-ref decoded.members 0)))
                (& big))
              "bigobj payload round-trips")]
          [(DecodeFailed _)
            (test.assert-true false "decode an archive holding a bigobj member")]))]))

(test
  archive-short-import-and-malformed-bigobj-members-are-refused
  (let
    [refused "archive member 0: invalid name, object format or payload"]
    [short-import : String
      (short_import.coff-import-short
        "example.dll"
        (short_import.CoffImportPlan "Func" "" 0 0 0 1))]
    (test.assert-string-eq
      (windows-member-error short-import)
      refused
      "a short import member is not an object")
    (match (coff_asm.assemble-windows-x64-object
      ".text\n.globl probe\nprobe: ret\n"
      true)
      [(Err _) (test.assert-true false "COFF fixture assembles")]
      [(Ok obj)
        (let
          [big
            (coff_fixture.to-bigobj
              (& (buf.to-array (buf.from-string (string.copy (& obj.bytes))))))]
          [truncated (__tl_make-array u8 40)]
          (for [i (iterator.range 0 40)]
            (set! (array-ref truncated i) (array-ref big i)))
          (test.assert-string-eq
            (windows-member-error (bytes->string truncated))
            refused
            "a truncated bigobj header is refused")
          (set! (array-ref big 12) (cast 0 : u8))
          (test.assert-string-eq
            (windows-member-error (bytes->string big))
            refused
            "a bigobj-shaped header with the wrong class ID is refused"))])))

(define (main) : i64
  0)