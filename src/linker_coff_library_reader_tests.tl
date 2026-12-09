;; Microsoft AMD64 libraries from llvm-ar, llvm-dlltool and the Windows SDK's
;; lib.exe output, plus the long-format import members of MSVC and LLVM import
;; libraries. The libraries are the PE integration case's fixtures; provenance
;; is in ../tests/integration/linker_pe/fixtures/coff_library_amd64/README.md
;; and tests/fixtures/coff_object_amd64/README.md.
(import linker_archive_core as ar)
(import linker_coff_library_reader as mslib)
(import linker_coff_object_reader as cor)
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.text_buf as text)
(import stdlib.test)

(include-bin
  llvm-lib
  "../tests/integration/linker_pe/fixtures/coff_library_amd64/lazy.lib.in")

(include-bin
  dlltool-lib
  "../tests/integration/linker_pe/fixtures/coff_library_amd64/kernel32-imports.lib.in")

(include-bin
  msvc-lib
  "../tests/integration/linker_pe/fixtures/coff_library_amd64/msvc-volatileaccessu.lib.in")

(include-bin
  msvc-descriptor
  "tests/fixtures/coff_object_amd64/msvc-import-descriptor.bin")

(include-bin
  msvc-null-descriptor
  "tests/fixtures/coff_object_amd64/msvc-null-import-descriptor.bin")

(include-bin
  msvc-null-thunk
  "tests/fixtures/coff_object_amd64/msvc-null-thunk.bin")

(include-bin
  llvm-descriptor
  "tests/fixtures/coff_object_amd64/llvm-import-descriptor.bin")

(include-bin
  llvm-null-descriptor
  "tests/fixtures/coff_object_amd64/llvm-null-import-descriptor.bin")

(include-bin
  llvm-null-thunk
  "tests/fixtures/coff_object_amd64/llvm-null-thunk.bin")

(include-bin llvm22-descriptor "tests/fixtures/coff_import_amd64/example-0.bin")

;; GNU dlltool topology (#11108); provenance in
;; ../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/README.md.
(include-bin
  gnu-lib
  "../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/libexample.a.in")

(include-bin
  gnu-func
  "../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/gnuex_s00001.o.in")

(include-bin
  gnu-data
  "../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/gnuex_s00002.o.in")

(include-bin
  gnu-ordinal
  "../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/gnuex_s00003.o.in")

(include-bin
  gnu-head
  "../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/gnuex_h.o.in")

(include-bin
  gnu-tail
  "../tests/integration/linker_pe/fixtures/gnu_dlltool_amd64/gnuex_t.o.in")

(define (owned [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    out))

(define (text-of [data : (& d (__tl_dyn-array u8))]) : String
  (byte_buf.to-string (byte_buf.from-array (owned data))))

(define (member-id [ordinal : i64]) : ar.ArchiveMemberId
  (ar.ArchiveMemberId (ar.ArchiveIdentity 3 0) ordinal 0))

(define (kind [m : (& m mslib.CoffMember)]) : String
  (match m
    [(Object o)
      (format.format
        "object {} {}"
        (match o.format
          [(Ordinary) "coff"]
          [(BigObj) "bigobj"])
        o.sections.len)]
    [(ShortImport r)
      (format.format "short {} {} {}" r.dll-key r.plan.public-name r.plan.kind)]
    [(ImportDescriptor dll) (format.format "descriptor {}" dll)]
    [(NullImportDescriptor) "null-descriptor"]
    [(NullThunk stem) (format.format "null-thunk {}" stem)]
    [(GnuImport g)
      (format.format
        "gnu-import {} {} ordinal {} hint {} kind {} mode {} head {}"
        g.plan.public-name
        g.plan.import-name
        g.plan.ordinal
        g.plan.hint
        g.plan.kind
        g.plan.name-mode
        g.head)]
    [(GnuHead label name) (format.format "gnu-head {} {}" label name)]
    [(GnuTail label dll key) (format.format "gnu-tail {} {} {}" label dll key)]
    [(Rejected reason at) (format.format "rejected {}@{}" reason at)]))

(define (classify-bytes [data : (& d (__tl_dyn-array u8))]) : String
  (kind (& (mslib.classify data (member-id 7)))))

;; Index names may hold a DEL byte (`<DEL><dll>_NULL_THUNK_DATA`).
(define (printable [raw : (& r str)] [start : i64] [size : i64]) : String
  (let
    [out : text.TextBuf (text.empty)]
    (for [i (iterator.range start (+ start size))]
      (let
        [c (cast (string.string-ref raw i) : i64)]
        (if (or (< c 32) (> c 126))
          (text.append! out (format.format "<{}>" c))
          (text.append! out (string.substring raw i 1)))))
    (text.render out)))

;; Physical members (`M ordinal header name size kind`) then index hints
;; (`H entry name ordinal`), or the failure.
(define (summary [raw : (& r str)]) : String
  (match (mslib.read "x.lib" raw (ar.ArchiveIdentity 3 0))
    [(Failed why) why]
    [(Library library)
      (let
        [out : text.TextBuf (text.empty)]
        (for [i (iterator.range 0 (array-length library.directory.members))]
          (let
            [m (& (array-ref library.directory.members i))]
            [name (& (array-ref library.members i))]
            [label
              (cond
                [(= i library.index-member) "first-index"]
                [(= i library.second-index-member) "second-index"]
                [(= i library.long-table-member) "longnames"]
                [else
                  (let
                    [bytes
                      (byte_buf.to-array
                        (byte_buf.from-bytes-range
                          (byte_buf.str-as-bytes raw)
                          m.payload-offset
                          m.payload-size))]
                    (kind
                      (&
                        (mslib.classify
                          (& bytes)
                          (ar.clone-archive-member-id (& m.id))))))])]
            (text.append!
              out
              (format.format
                "M\t{}\t{}\t{}\t{}\t{}\n"
                m.id.ordinal
                m.id.header-offset
                (printable raw name.name-offset name.name-size)
                m.payload-size
                label))))
        (for [i (iterator.range 0 (array-length library.hints))]
          (let
            [h (& (array-ref library.hints i))]
            (text.append!
              out
              (format.format
                "H\t{}\t{}\t{}\n"
                i
                (printable raw h.name-offset h.name-size)
                h.target.ordinal))))
        (text.render out))]))

(define (llvm-summary) : String
  "M\t0\t8\t/\t54\tfirst-index\nM\t1\t122\t/\t64\tsecond-index\nM\t2\t246\t//\t28\tlongnames\nM\t3\t334\tanswer_provider_member.obj\t325\tobject coff 3\nM\t4\t720\tsecond.obj\t287\tobject coff 3\nM\t5\t1068\tsecond.obj\t321\tobject coff 3\nH\t0\tlib_answer\t3\nH\t1\tlib_second\t4\nH\t2\tlib_unused_odd\t5\n")

;; Both linker members, longnames, duplicate member names with distinct
;; physical identities and odd payload padding; index order is kept.
(define (library-tests) : unit
  (test.assert-string-eq
    (summary (& (text-of (& llvm-lib))))
    (llvm-summary)
    "llvm-ar")
  (test.assert-string-eq
    (summary (& (text-of (& dlltool-lib))))
    "M\t0\t8\t/\t174\tfirst-index\nM\t1\t242\t/\t184\tsecond-index\nM\t2\t486\tkernel32.dll\t373\tdescriptor kernel32.dll\nM\t3\t920\tkernel32.dll\t127\tnull-descriptor\nM\t4\t1108\tkernel32.dll\t164\tnull-thunk kernel32\nM\t5\t1332\tkernel32.dll\t45\tshort kernel32.dll ExitProcess 0\nM\t6\t1438\tkernel32.dll\t46\tshort kernel32.dll GetTickCount 0\nH\t0\t__IMPORT_DESCRIPTOR_kernel32\t2\nH\t1\t__NULL_IMPORT_DESCRIPTOR\t3\nH\t2\t<127>kernel32_NULL_THUNK_DATA\t4\nH\t3\t__imp_ExitProcess\t5\nH\t4\tExitProcess\t5\nH\t5\t__imp_GetTickCount\t6\nH\t6\tGetTickCount\t6\n"
    "llvm-dlltool")
  (test.assert-string-eq
    (summary (& (text-of (& msvc-lib))))
    (cat.str-cat
      "M\t0\t8\t/\t130\tfirst-index\nM\t1\t198\t/\t132\tsecond-index\nM\t2\t390\t//\t176\tlongnames\n"
      "M\t3\t626\td:\\os\\obj\\amd64fre\\minkernel\\ntos\\rtl\\volaccess\\user\\objfre\\amd64\\volatileaccesscommon.obj\t7263\tobject coff 6\n"
      "M\t4\t7950\td:\\os\\obj\\amd64fre\\minkernel\\ntos\\rtl\\volaccess\\user\\objfre\\amd64\\volatileaccess.obj\t2192\tobject coff 7\n"
      "H\t0\tRtlCopyDeviceMemory\t3\nH\t1\tRtlCopyVolatileMemory\t4\nH\t2\tRtlMoveVolatileMemory\t4\nH\t3\tRtlSetVolatileMemory\t4\nH\t4\tRtlpCopyDeviceMemory\t4\n")
    "lib.exe"))

(define (import-member-tests) : unit
  (test.assert-string-eq
    (classify-bytes (& msvc-descriptor))
    "descriptor KERNEL32.dll"
    "MSVC descriptor")
  (test.assert-string-eq
    (classify-bytes (& msvc-null-descriptor))
    "null-descriptor"
    "MSVC null descriptor")
  (test.assert-string-eq
    (classify-bytes (& msvc-null-thunk))
    "null-thunk KERNEL32"
    "MSVC null thunk")
  (test.assert-string-eq
    (classify-bytes (& llvm-descriptor))
    "descriptor kernel32.dll"
    "LLVM descriptor")
  (test.assert-string-eq
    (classify-bytes (& llvm-null-descriptor))
    "null-descriptor"
    "LLVM null descriptor")
  (test.assert-string-eq
    (classify-bytes (& llvm-null-thunk))
    "null-thunk kernel32"
    "LLVM null thunk")
  (test.assert-string-eq
    (classify-bytes (& llvm22-descriptor))
    "descriptor example.dll"
    "LLVM 22 descriptor"))

;; The byte at `at` of `data` replaced by `value` must leave a near miss.
(define (near-miss!
  [data : (& d (__tl_dyn-array u8))]
  [at : i64]
  [value : i64]
  [header : i64]
  [what : String]) : unit
  (let
    [bad (owned data)]
    (set! (array-ref bad at) (cast value : u8))
    (test.assert-string-eq
      (classify-bytes (& bad))
      (format.format "rejected unsupported long-format import member@{}" header)
      what)))

(define (section-header [data : (& d (__tl_dyn-array u8))] [name : (& str)]) : i64
  (match (cor.read data (& (cor.default-limits)))
    [(Object o)
      (for [i (iterator.range 0 o.sections.len)]
        (when
          (string.eq (& (array-ref o.sections.slots i).name) name)
          (return (array-ref o.sections.slots i).header)))
      -1]
    [_ -1]))

(define (section-data [data : (& d (__tl_dyn-array u8))] [name : (& str)]) : i64
  (le.read-u32 data (+ (section-header data name) 20)))

(define (relocation-table [data : (& d (__tl_dyn-array u8))] [name : (& str)]) : i64
  (le.read-u32 data (+ (section-header data name) 24)))

(define (near-miss-tests) : unit
  (let
    [table (section-header (& msvc-descriptor) ".idata$2")]
    [rows (relocation-table (& msvc-descriptor) ".idata$2")]
    [names (section-data (& msvc-descriptor) ".idata$6")]
    (near-miss!
      (& msvc-descriptor)
      (+ (section-data (& msvc-descriptor) ".idata$2") 5)
      1
      table
      "nonzero descriptor")
    (near-miss!
      (& msvc-descriptor)
      (+ rows 8)
      1
      table
      "ADDR64 descriptor field")
    (near-miss! (& msvc-descriptor) rows 4 table "relocation at offset 4")
    (near-miss! (& msvc-descriptor) (+ table 36) 0x60 table "descriptor flags")
    (near-miss!
      (& msvc-descriptor)
      (+ names 13)
      65
      table
      "bytes after the DLL name")
    (near-miss! (& msvc-descriptor) names 0 table "empty DLL name")
    (near-miss!
      (& msvc-descriptor)
      (+ names 3)
      47
      table
      "DLL name with a slash")
    (near-miss!
      (& msvc-descriptor)
      (+ table 7)
      55
      table
      "per-symbol `.idata$7`"))
  (let
    [table (section-header (& llvm-descriptor) ".idata$2")]
    [strings
      (+
        (le.read-u32 (& llvm-descriptor) 8)
        (* 18 (le.read-u32 (& llvm-descriptor) 12)))]
    ;; `__IMPORT_DESCRIPTOR_kernel32` no longer names the DLL's stem.
    (near-miss! (& llvm-descriptor) (+ strings 24) 75 table "descriptor symbol"))
  (let
    [iat (section-header (& msvc-null-thunk) ".idata$5")]
    (near-miss!
      (& msvc-null-thunk)
      (+ (section-data (& msvc-null-thunk) ".idata$4") 2)
      9
      iat
      "nonzero lookup entry")
    (near-miss! (& msvc-null-thunk) (+ iat 39) 0x40 iat "null thunk flags"))
  (let
    [table (section-header (& msvc-null-descriptor) ".idata$3")]
    (near-miss!
      (& msvc-null-descriptor)
      (+ (section-data (& msvc-null-descriptor) ".idata$3") 19)
      1
      table
      "nonzero null descriptor")))

;; Per-symbol members, head and tail as GNU dlltool writes them, and the
;; library that holds them (a GNU-format archive with one index).
(define (gnu-member-tests) : unit
  (test.assert-string-eq
    (classify-bytes (& gnu-func))
    "gnu-import Func Func ordinal 0 hint 3 kind 0 mode 1 head _head_libexample_a"
    "code import by name")
  (test.assert-string-eq
    (classify-bytes (& gnu-data))
    "gnu-import Data Data ordinal 0 hint 2 kind 1 mode 1 head _head_libexample_a"
    "data import by name")
  (test.assert-string-eq
    (classify-bytes (& gnu-ordinal))
    "gnu-import Ord  ordinal 7 hint 0 kind 0 mode 0 head _head_libexample_a"
    "code import by ordinal")
  (test.assert-string-eq
    (classify-bytes (& gnu-head))
    "gnu-head _head_libexample_a libexample_a_iname"
    "head")
  (test.assert-string-eq
    (classify-bytes (& gnu-tail))
    "gnu-tail libexample_a_iname example.dll example.dll"
    "tail")
  (test.assert-string-eq
    (summary (& (text-of (& gnu-lib))))
    "M\t0\t8\t/\t112\tfirst-index\nM\t1\t180\tgnuex_h.o\t640\tgnu-head _head_libexample_a libexample_a_iname\nM\t2\t880\tgnuex_s00001.o\t590\tgnu-import Func Func ordinal 0 hint 3 kind 0 mode 1 head _head_libexample_a\nM\t3\t1530\tgnuex_s00002.o\t554\tgnu-import Data Data ordinal 0 hint 2 kind 1 mode 1 head _head_libexample_a\nM\t4\t2144\tgnuex_s00003.o\t561\tgnu-import Ord  ordinal 7 hint 0 kind 0 mode 0 head _head_libexample_a\nM\t5\t2766\tgnuex_t.o\t545\tgnu-tail libexample_a_iname example.dll example.dll\nH\t0\t_head_libexample_a\t1\nH\t1\tFunc\t2\nH\t2\t__imp_Func\t2\nH\t3\t__imp_Data\t3\nH\t4\tOrd\t4\nH\t5\t__imp_Ord\t4\nH\t6\tlibexample_a_iname\t5\n"
    "GNU dlltool library"))

(define (symbol-field
  [data : (& d (__tl_dyn-array u8))]
  [index : i64]
  [field : i64]) : i64
  (+ (le.read-u32 data 8) (* 18 index) field))

(define (gnu-near-miss-tests) : unit
  (let
    [h (section-header (& gnu-func) ".idata$7")]
    (near-miss!
      (& gnu-func)
      (+ (relocation-table (& gnu-func) ".text") 8)
      1
      h
      "ADDR64 thunk relocation")
    (near-miss!
      (& gnu-func)
      (section-data (& gnu-func) ".text")
      0xe9
      h
      "direct jump thunk")
    (near-miss!
      (& gnu-func)
      (+ (relocation-table (& gnu-func) ".idata$7") 4)
      3
      h
      "head reference to a section symbol")
    (near-miss!
      (& gnu-func)
      (+ (relocation-table (& gnu-func) ".idata$4") 4)
      4
      h
      "lookup slot against .idata$5")
    (near-miss!
      (& gnu-func)
      (+ (section-data (& gnu-func) ".idata$5") 3)
      1
      h
      "nonzero named IAT slot")
    (near-miss!
      (& gnu-func)
      (+ (section-data (& gnu-func) ".idata$6") 7)
      1
      h
      "nonzero hint/name pad")
    (near-miss!
      (& gnu-func)
      (+ (section-data (& gnu-func) ".idata$6") 2)
      0
      h
      "empty import name")
    (near-miss!
      (& gnu-func)
      (+ (section-header (& gnu-func) ".data") 1)
      0x72
      h
      "renamed .data section")
    (near-miss!
      (& gnu-func)
      (symbol-field (& gnu-func) 7 16)
      3
      h
      "static public thunk")
    (near-miss!
      (& gnu-func)
      (symbol-field (& gnu-func) 9 12)
      1
      h
      "defined head symbol")
    (near-miss!
      (& gnu-func)
      (symbol-field (& gnu-func) 3 17)
      1
      h
      "section symbol with an auxiliary record"))
  (let
    [h (section-header (& gnu-data) ".idata$7")]
    (near-miss!
      (& gnu-data)
      (symbol-field (& gnu-data) 7 12)
      6
      h
      "IAT symbol outside .idata$5"))
  (let
    [h (section-header (& gnu-ordinal) ".idata$7")]
    (near-miss!
      (& gnu-ordinal)
      (+ (section-data (& gnu-ordinal) ".idata$5") 7)
      0
      h
      "ordinal slot without bit 63")
    (near-miss!
      (& gnu-ordinal)
      (section-data (& gnu-ordinal) ".idata$4")
      8
      h
      "lookup ordinal differs")
    (near-miss!
      (& gnu-ordinal)
      (section-data (& gnu-ordinal) ".idata$5")
      0
      h
      "ordinal zero"))
  (let
    [h (section-header (& gnu-head) ".idata$2")]
    (near-miss!
      (& gnu-head)
      (+ (relocation-table (& gnu-head) ".idata$2") 10)
      8
      h
      "DLL-name row at offset 8")
    (near-miss!
      (& gnu-head)
      (+ (section-data (& gnu-head) ".idata$2") 4)
      1
      h
      "nonzero head descriptor"))
  (let
    [h (section-header (& gnu-tail) ".idata$4")]
    (near-miss!
      (& gnu-tail)
      (+ (section-data (& gnu-tail) ".idata$7") 3)
      47
      h
      "DLL name with a slash")
    (near-miss!
      (& gnu-tail)
      (+ (section-data (& gnu-tail) ".idata$7") 11)
      65
      h
      "unterminated DLL name")
    (near-miss!
      (& gnu-tail)
      (+ (section-data (& gnu-tail) ".idata$5") 2)
      1
      h
      "nonzero tail terminator")))

(define (bytes-of [raw : (& r str)]) : (__tl_dyn-array u8)
  (byte_buf.to-array (byte_buf.from-string (string.copy raw))))

(define (from-bytes [data : (__tl_dyn-array u8)]) : String
  (byte_buf.to-string (byte_buf.from-array data)))

;; `data` with ASCII `replacement` written at `at`.
(define (patched-text
  [data : (& d (__tl_dyn-array u8))]
  [at : i64]
  [replacement : (& str)]) : String
  (let
    [out (owned data)]
    (for [i (iterator.range 0 (string.string-length replacement))]
      (set!
        (array-ref out (+ at i))
        (cast (string.string-ref replacement i) : u8)))
    (from-bytes out)))

;; `data` with a `width`-byte little- or big-endian `value` at `at`.
(define (patched
  [data : (& d (__tl_dyn-array u8))]
  [at : i64]
  [width : i64]
  [big : bool]
  [value : i64]) : String
  (let
    [out (owned data)]
    (for [i (iterator.range 0 width)]
      (set!
        (array-ref
          out
          (+
            at
            (if big
              (- (- width 1) i)
              i)))
        (cast (bit-and (shr value (* 8 i)) 255) : u8)))
    (from-bytes out)))

(define (prefix [data : (& d (__tl_dyn-array u8))] [size : i64]) : String
  (let
    [out (__tl_make-array u8 size)]
    (for [i (iterator.range 0 size)]
      (set! (array-ref out i) (array-ref data i)))
    (from-bytes out)))

(define (rejects [raw : String] [want : String] [what : String]) : unit
  (test.assert-string-eq (summary (& raw)) want what))

;; Every structure of the llvm-ar library, truncated or forged. Its first
;; index starts at payload byte 68, the second at 182, longnames at 306 and
;; the members' headers at 334, 720 and 1068.
(define (malformed-tests) : unit
  (for [cut (iterator.range 0 (array-length (& llvm-lib)))]
    (let
      [raw (prefix (& llvm-lib) cut)]
      (match (mslib.read "x.lib" (& raw) (ar.ArchiveIdentity 3 0))
        [(Library _)
          (test.assert-true false (format.format "prefix {} accepted" cut))]
        [(Failed _) unit])))
  (rejects
    (patched (& llvm-lib) 68 4 true 0x7fffffff)
    "x.lib member 0 at byte 68: invalid archive index size or mapping"
    "first index count")
  (rejects
    (patched (& llvm-lib) 76 4 true 730)
    "x.lib member 0 index entry 1 at byte 76: archive index offset does not name a member header"
    "first index offset inside a header")
  (rejects
    (patched (& llvm-lib) 76 4 true 1450)
    "x.lib member 0 index entry 1 at byte 76: archive index offset does not name a member header"
    "first index offset past the archive")
  (rejects
    (patched-text (& llvm-lib) 120 "xx")
    "x.lib member 0 index entry 2 at byte 122: unterminated archive index symbol"
    "unterminated first index string")
  (rejects
    (patched (& llvm-lib) 186 4 false 335)
    "x.lib member 1 index entry 0 at byte 186: archive index offset does not name a member header"
    "second index member offset")
  (rejects
    (patched (& llvm-lib) 202 2 false 3)
    "x.lib member 1 index entry 0 at byte 202: invalid archive index size or mapping"
    "second index member number")
  (rejects
    (patched (& llvm-lib) 202 2 false 0)
    "x.lib member 1 index entry 0 at byte 202: invalid archive index size or mapping"
    "second index member number zero")
  (rejects
    (patched-text (& llvm-lib) 208 "lib_second")
    "x.lib member 1 index entry 0 at byte 212: invalid archive index size or mapping"
    "second index strings out of order")
  (rejects
    (patched (& llvm-lib) 198 4 false 4)
    "x.lib member 1 at byte 198: invalid archive index size or mapping"
    "second index symbol count")
  (rejects
    (patched-text (& llvm-lib) 122 "//")
    "x.lib member 1 at byte 183: invalid archive member name"
    "second linker member replaced by longnames")
  (rejects
    (patched-text (& llvm-lib) 334 "/99")
    "x.lib member 3 at byte 334: invalid archive long-name reference"
    "longname reference outside the table")
  (rejects
    (patched-text (& llvm-lib) 768 "99999999")
    "x.lib member 4 at byte 780: archive member payload is out of range"
    "member size past the archive")
  (rejects
    (patched-text (& llvm-lib) 1128 "!<arch>\n")
    "x.lib member 5 at byte 1128: unsupported archive member"
    "nested archive member"))

(define (self-test) : unit
  (library-tests)
  (import-member-tests)
  (near-miss-tests)
  (gnu-member-tests)
  (gnu-near-miss-tests)
  (malformed-tests))

(test coff-library-members-and-indexes (library-tests))

(test coff-library-long-import-members (import-member-tests) (near-miss-tests))

(test coff-library-gnu-dlltool-members (gnu-member-tests) (gnu-near-miss-tests))

(test coff-library-malformed-archives (malformed-tests))