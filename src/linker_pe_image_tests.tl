;; A Win64 image linked from checked-in clang and llvm-dlltool inputs
;; (`tests/fixtures/pe-image`). With a dynamic base its bytes equal the
;; checked-in golden, whose llvm-readobj dump sits beside it; with the EXE
;; profile's fixed base it has no `.reloc`. The independent verifier rejects
;; mutated import and base relocation fields of the golden.
(import compiler_runtime_bindings as runtime)
(import linker_gc_core as gc)
(import linker_pe_base_reloc as reloc)
(import linker_pe_icf as icf)
(import linker_pe_imports as imp)
(import linker_pe_input as input)
(import linker_pe_exports as ex)
(import linker_pe_layout as layout)
(import linker_pe_resolve as resolve)
(import linker_pe_static as linker)
(import linker_pe_verify as verify)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(include-bin start-object "../tests/fixtures/pe-image/start.obj.in")

(include-bin example-lib "../tests/fixtures/pe-image/example.lib.in")

(include-bin kernel32-lib "../tests/fixtures/pe-image/kernel32-upper.lib.in")

(include-bin golden "../tests/fixtures/pe-image/dynamic.exe.in")

(define (owned [data : (& d (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    out))

(defstruct Linked
  (state imp.State)
  (image linker.VerifiedImage))

(defenum ResultLinked
  (Ok Linked)
  (Err String))

;; `linker.resolve-image` over in-memory inputs: the uppercase KERNEL32.DLL
;; archive, then example.dll's, then the entry object.
(define (link [rebase : reloc.Rebase]) : ResultLinked
  (let
    [s (imp.new)]
    [g (graph.new)]
    [libs (resolve.new)]
    [inspect (resolve.inspection false)]
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    (try
      (resolve.add-archive!
        (&mut libs)
        "kernel32-upper.lib"
        (buf.to-string (buf.from-array (owned (& kernel32-lib))))))
    (try
      (resolve.add-archive!
        (&mut libs)
        "example.lib"
        (buf.to-string (buf.from-array (owned (& example-lib))))))
    (try
      (resolve.admit!
        (&mut g)
        (&mut libs.keys)
        (& libs.paths)
        (&mut inspect)
        (input.primary)
        (owned (& start-object))))
    (try (resolve.select! (&mut g) (&mut libs) (&mut s) (&mut inspect)))
    (try (icf.fold! (&mut g)))
    (let
      [image (try (linker.image! (&mut g) (& s) false rebase))]
      (Ok (Linked s image)))))

(define (linked [rebase : reloc.Rebase]) : Linked
  (match (link rebase)
    [(Ok l) l]
    [(Err why)
      (test.assert-true false why)
      (Linked
        (imp.new)
        (linker.VerifiedImage
          (buf.new)
          0
          (layout.TlsClaim 0 0 0 0 0)
          0
          (reloc.fixed)
          (linker.Selection.Omitted)
          (layout.directories)))]))

(define (bytes-of [l : (& Linked)]) : (__tl_dyn-array u8)
  (buf.to-array (buf.from-bytes (buf.as-bytes (& l.image.bytes)))))

(define (data-directory [out : (& (__tl_dyn-array u8))] [index : i64]) : i64
  (le.read-u32 out (+ layout.optional 112 (* index 8))))

;; The file offset of `rva`, from the image's own section table.
(define (file-of [out : (& (__tl_dyn-array u8))] [rva : i64]) : i64
  (for [i (iterator.range 0 (le.read-u16 out (+ layout.pe 6)))]
    (let
      [at (+ layout.table (* 40 i))]
      [va (le.read-u32 out (+ at 12))]
      (when
        (and (>= rva va) (< rva (+ va (le.read-u32 out (+ at 8)))))
        (return (+ (le.read-u32 out (+ at 20)) (- rva va))))))
  -1)

(define (verdict [out : (& (__tl_dyn-array u8))] [l : (& Linked)]) : String
  (match (verify.verify
    out
    (& l.state)
    l.image.entry
    (& l.image.tls)
    l.image.thunk
    (& l.image.relocations)
    (& (ex.none)))
    [(Ok) ""]
    [(Err why) why]))

;; Overwrite `width` bytes at file offset `at`, verify, then restore.
(define (rejects
  [out : (&mut (__tl_dyn-array u8))]
  [l : (& Linked)]
  [at : i64]
  [width : i64]
  [value : i64]
  [message : (& str)]) : unit
  (let
    [old (le.read-u64 out at)]
    (cond
      [(= width 2) (le.set-u16! out at value)]
      [(= width 4) (le.set-u32! out at value)]
      [else (le.set-u64! out at value)])
    (test.assert-string-eq (verdict out l) message "mutated image")
    (le.set-u64! out at old)))

(test
  pe-dynamic-image-golden
  (let
    [l (linked (reloc.Dynamic))]
    [out (bytes-of (& l))]
    (test.assert-i64-eq
      (array-length out)
      (array-length (& golden))
      "golden image length")
    (for [i (iterator.range 0 (array-length out))]
      (unless
        (= (array-ref out i) (array-ref golden i))
        (test.assert-i64-eq i -1 "first byte differing from the golden image")
        (return unit)))
    (test.assert-i64-eq
      (le.read-u16 (& out) (+ layout.pe 22))
      0x22
      "no RELOCS_STRIPPED")
    (test.assert-i64-eq
      (le.read-u16 (& out) (+ layout.optional 70))
      0x160
      "DYNAMIC_BASE | HIGH_ENTROPY_VA | NX_COMPAT")
    ;; Three .data sites on two pages, one .rdata site; the ADDR32NB import
    ;; tables and REL32 thunks need none.
    (test.assert-i64-eq
      (array-length l.image.relocations.sites)
      6
      "registered sites")
    ;; A second link is byte-identical.
    (let
      [again (bytes-of (& (linked (reloc.Dynamic))))]
      (for [i (iterator.range 0 (array-length out))]
        (test.assert-i64-eq
          (cast (array-ref again i) : i64)
          (cast (array-ref out i) : i64)
          "deterministic image")))))

(test
  pe-fixed-image
  ;; The EXE profile's fixed base strips relocations: no `.reloc`, a zero
  ;; directory and RELOCS_STRIPPED, with the same import tables.
  (let
    [l (linked (reloc.Fixed))]
    [out (bytes-of (& l))]
    (test.assert-i64-eq
      (le.read-u16 (& out) (+ layout.pe 22))
      0x23
      "RELOCS_STRIPPED")
    (test.assert-i64-eq
      (le.read-u16 (& out) (+ layout.optional 70))
      0x100
      "NX only")
    (test.assert-i64-eq
      (data-directory (& out) 5)
      0
      "no base relocation directory")
    (test.assert-i64-eq (reloc.size (& l.image.relocations)) 0 "no blocks")
    (test.assert-i64-eq
      (le.read-u16 (& out) (+ layout.pe 6))
      (- (le.read-u16 (& golden) (+ layout.pe 6)) 1)
      "one section fewer")))

(test
  pe-image-verifier-mutations
  (let
    [l (linked (reloc.Dynamic))]
    [out (bytes-of (& l))]
    [descriptor (file-of (& out) (data-directory (& out) 1))]
    [lookup (le.read-u32 (& out) descriptor)]
    [hint-name (le.read-u32 (& out) (file-of (& out) lookup))]
    [blocks (file-of (& out) (data-directory (& out) 5))]
    (test.assert-string-eq (verdict (& out) (& l)) "" "golden verifies")
    ;; Import descriptor, lookup/address tables, hint/name record, thunk.
    (rejects
      (&mut out)
      (& l)
      (+ descriptor 4)
      4
      1
      "invalid PE import descriptor TimeDateStamp or ForwarderChain at RVA 0x5000")
    (rejects
      (&mut out)
      (& l)
      (file-of (& out) (+ lookup 32))
      8
      1
      "invalid PE import lookup table terminator at RVA 0x5060")
    (rejects
      (&mut out)
      (& l)
      (file-of (& out) (le.read-u32 (& out) (+ descriptor 16)))
      4
      (+ hint-name 2)
      "invalid PE import address table entry at RVA 0x5080")
    (rejects
      (&mut out)
      (& l)
      (file-of (& out) hint-name)
      2
      0x7777
      "invalid PE import hint at RVA 0x50da")
    (rejects
      (&mut out)
      (& l)
      (+ (file-of (& out) l.image.thunk) 2)
      4
      0
      "invalid PE import thunk jump at RVA 0x1032")
    ;; Base relocation blocks: alignment, duplicate site, type, directory.
    (rejects
      (&mut out)
      (& l)
      (+ blocks 4)
      4
      14
      "invalid base relocation block size 14 at +0x0")
    (rejects
      (&mut out)
      (& l)
      (+ blocks 10)
      2
      (le.read-u16 (& out) (+ blocks 8))
      "unsorted, duplicate or overlapping base relocation 0x2000")
    (rejects
      (&mut out)
      (& l)
      (+ blocks 8)
      2
      0x3000
      "unsupported base relocation type 3 at 0x2000")
    (rejects
      (&mut out)
      (& l)
      (+ layout.optional 112 44)
      4
      (- (le.read-u32 (& out) (+ layout.optional 112 44)) 4)
      "invalid PE base relocation directory")
    ;; An incoherent characteristics pair, then a coherent fixed-base claim
    ;; on an image planned with a dynamic base.
    (rejects
      (&mut out)
      (& l)
      (+ layout.pe 22)
      2
      0x23
      "invalid PE header Characteristics at +0x56: found 0x23, expected a rebasing profile coherent with DllCharacteristics")
    (le.set-u16! (&mut out) (+ layout.optional 70) 0x100)
    (rejects
      (&mut out)
      (& l)
      (+ layout.pe 22)
      2
      0x23
      "PE characteristics disagree with the rebasing profile")))

;; A 4-byte template followed by a 4 KiB `.tls$Z` zero tail, larger than the
;; 512-byte file alignment. The synthesized directory's raw template spans
;; the whole `.tls` section with no zero fill, and every tail byte is in the
;; file as zero.
(define (tls-link) : ResultLinked
  (let
    [s (imp.new)]
    [g (graph.new)]
    [code (__tl_make-array u8 1)]
    [template (__tl_make-array u8 4)]
    (set! (array-ref code 0) 0xc3)
    (set! (array-ref template 0) 17)
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".text" input.code 16 1 code -1 -1 0))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".tls$B" input.tls 16 4 template -1 -1 0))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection
        ".tls$Z"
        input.tls
        4
        4096
        (__tl_make-array u8 0)
        -1
        -1
        0))
    (try
      (imp.symbol!
        (&mut g)
        (string.copy (& runtime.windows-process-entry))
        1
        0
        true))
    (for [i (iterator.range 1 4)]
      (graph.root! (&mut g) i (gc.Forced)))
    (try (graph.mark! (&mut g)))
    (let
      [image (try (linker.image! (&mut g) (& s) false (reloc.Fixed)))]
      (Ok (Linked s image)))))

(test
  pe-tls-template-spans-zero-tail
  (match (tls-link)
    [(Err why) (test.assert-true false why)]
    [(Ok l)
      (let
        [out (bytes-of (& l))]
        [at (file-of (& out) (data-directory (& out) 9))]
        [start (- (le.read-u64 (& out) at) layout.base-va)]
        [end (- (le.read-u64 (& out) (+ at 8)) layout.base-va)]
        [base (file-of (& out) start)]
        (test.assert-string-eq (verdict (& out) (& l)) "" "TLS image verifies")
        (test.assert-i64-eq
          (- end start)
          4100
          "raw template spans the zero tail")
        (test.assert-i64-eq (le.read-u32 (& out) (+ at 32)) 0 "SizeOfZeroFill")
        (test.assert-i64-eq
          (le.read-u32 (& out) (+ at 36))
          0x500000
          "alignment")
        (test.assert-i64-eq
          (le.read-u32 (& out) base)
          17
          "initialized template")
        (test.assert-true
          (<= (+ base (- end start)) (array-length out))
          "zero tail present in the file")
        (for [i (iterator.range 4 (- end start))]
          (unless
            (= (array-ref out (+ base i)) 0)
            (test.assert-i64-eq i -1 "first non-zero tail byte")
            (return unit)))
        (rejects
          (&mut out)
          (& l)
          (+ at 32)
          4
          4
          "invalid PE static TLS directory: SizeOfZeroFill")
        (rejects
          (&mut out)
          (& l)
          (+ at 8)
          8
          (+ layout.base-va start 4)
          "invalid PE static TLS directory: raw data bounds"))]))

;; Each mutated header field fails with its own name, offset and found value.
(test
  pe-header-field-mutations
  (let
    [l (linked (reloc.Dynamic))]
    [out (bytes-of (& l))]
    [o layout.optional]
    [t layout.table]
    [names : (Array String 15)
      (array
        "DOS header"
        "e_lfanew"
        "Machine"
        "TimeDateStamp"
        "SectionAlignment"
        "FileAlignment"
        "CheckSum"
        "Subsystem"
        "LoaderFlags"
        "NumberOfRvaAndSizes"
        "SizeOfHeaders"
        "section 0 Name"
        ".text VirtualAddress"
        ".text Characteristics"
        "SizeOfCode")]
    [offsets : (Array i64 15)
      (array
        2
        60
        (+ layout.pe 4)
        (+ layout.pe 8)
        (+ o 32)
        (+ o 36)
        (+ o 64)
        (+ o 68)
        (+ o 104)
        (+ o 108)
        (+ o 60)
        t
        (+ t 12)
        (+ t 36)
        (+ o 4))]
    [widths : (Array i64 15) (array 2 4 2 4 4 4 4 2 4 4 4 4 4 4 4)]
    [values : (Array i64 15)
      (array
        1
        0x80
        0x14c
        1
        0x2000
        0x400
        1
        2
        1
        15
        0x1000
        0x58585858
        0x2000
        0xe0000020
        0)]
    (for [i (iterator.range 0 15)]
      (let
        [at (array-ref offsets i)]
        [value (array-ref values i)]
        [old (le.read-u32 (& out) at)]
        (if (= (array-ref widths i) 2)
          (le.set-u16! (&mut out) at value)
          (le.set-u32! (&mut out) at value))
        (let
          [why (verdict (& out) (& l))]
          [prefix
            (format.format
              "invalid PE header {} at +{:#x}: found {:#x}, expected"
              (string.copy (& (array-ref names i)))
              at
              (if (= i 11)
                (le.read-u64 (& out) at)
                value))]
          (test.assert-true
            (string.is-string-prefix-at (& why) (& prefix) 0)
            why))
        (le.set-u32! (&mut out) at old)))))