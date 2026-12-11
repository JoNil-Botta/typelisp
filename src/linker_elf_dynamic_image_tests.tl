;; The dynamic image writer (#8298) on synthetic graphs: each emitted table is
;; read back through the shared decoders and checked against the typed
;; decisions the writer returns.
(import linker_elf_dynamic_image as image)
(import linker_elf_dynamic_bind as bind)
(import linker_elf_dynamic_loader as loader)
(import linker_elf_dynamic as dynamic)
(import linker_elf_version_codec as versions)
(import linker_elf_dso_select as select)
(import linker_elf_image_validate as validate)
(import linker_elf_static_input as input)
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_elf_static_layout as layout)
(import linker_elf_dynamic_image_got as relaxation)
(import stdlib.byte_le as le)
(import stdlib.vector)
(import (vector.vector select.NeededProvider core) as needed_vec)
(import (vector.vector select.NeededVersion core) as version_vec)
(import (vector.vector select.Binding core) as binding_vec)
(import (vector.vector select.Diagnostic core) as diagnostic_vec)
(import (vector.vector String) as strings)
(import (vector.vector i64 core) as ints)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)

(include-bin
  tls-lib-sframe
  "../tests/fixtures/elf-dynamic-image/tls-lib-sframe.o.in")

(define r-64 : i64
  1)
(define r-pc32 : i64
  2)
(define r-plt32 : i64
  4)
(define r-rex-gotpcrelx : i64
  42)

(define (section!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [class : i64]
  [size : i64]) : i64
  (let
    [index : i64 g.sections.len]
    (graph.add-section!
      g
      (graph.LinkSection
        (string.copy name)
        class
        16
        size
        (__tl_make-array u8 size)
        -1
        -1
        0))
    index))

;; A global symbol; `kind` is its st_type (1 object, 2 function).
(define (symbol!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [value : i64]
  [kind : i64]) : i64
  (let
    [index : i64 g.symbols.len]
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        section
        value
        true
        false
        false
        false
        (bit-or 16 kind)
        0
        8))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add symbol")])
    index))

(define (edge!
  [g : (&mut graph.Graph)]
  [section : i64]
  [offset : i64]
  [symbol : i64]
  [kind : i64]
  [addend : i64]) : unit
  (graph.add-edge! g section (graph.LinkEdge symbol offset kind addend -1)))

;; libc.so.6 defining `puts` at GLIBC_2.2.5 and the object `stdout`.
(define (selection [names : (& (__tl_dyn-array String))]) : select.DsoSelection
  (let
    [needed : needed_vec.Vec (needed_vec.new)]
    [found : version_vec.Vec (version_vec.new)]
    [bindings : binding_vec.Vec (binding_vec.new)]
    (version_vec.push-ref!
      (&mut found)
      (select.NeededVersion "GLIBC_2.2.5" 0 2))
    (needed_vec.push-ref!
      (&mut needed)
      (select.NeededProvider 0 "libc.so.6" found))
    (for [i (iterator.range 0 (array-length names))]
      (binding_vec.push-ref!
        (&mut bindings)
        (select.Binding
          (string.copy (& (array-ref names i)))
          (string.copy (& (array-ref names i)))
          "GLIBC_2.2.5"
          (select.DefaultVersion)
          false
          false
          (select.BoundDso 0 (+ i 1) 0))))
    (select.DsoSelection
      needed
      bindings
      (ints.new)
      (strings.new)
      (diagnostic_vec.new))))

(define (providers) : (__tl_dyn-array bind.Provider)
  (__tl_make-array
    (bind.Provider
      "puts"
      0
      true
      bind.provider-function
      0
      false
      false
      1
      12
      64
      "")
    (bind.Provider
      "stdout"
      0
      true
      bind.provider-object
      8
      false
      false
      2
      20
      128
      "")))

(define (pie-plan) : loader.LoaderPlan
  (loader.LoaderPlan
    true
    (bind.Pie)
    "/lib64/ld-linux-x86-64.so.2"
    ""
    "$ORIGIN/lib"
    dynamic.df-bind-now
    (bit-or dynamic.df-1-now dynamic.df-1-pie)
    true
    true
    (loader.executable-segments true)))

(define (dso-plan) : loader.LoaderPlan
  (loader.LoaderPlan
    true
    (bind.Dso)
    ""
    "libdemo.so.1"
    ""
    dynamic.df-bind-now
    dynamic.df-1-now
    false
    true
    (loader.shared-segments true)))

;; A PIE: `_start` calls `puts` through the PLT, loads its address through
;; the GOT, loads `stdout` through the GOT and calls itself PC-relatively; .data
;; holds `puts` (R_X86_64_64) and `_start` (R_X86_64_RELATIVE).
(define (link-pie) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 64)]
    [data : i64 (section! (&mut g) ".data" input.data 16)]
    [start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [puts : i64 (symbol! (&mut g) "puts" graph.undefined 0 0)]
    [out : i64 (symbol! (&mut g) "stdout" graph.undefined 0 0)]
    [names : (__tl_dyn-array String) (__tl_make-array String 2)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (set! (array-ref names 0) "puts")
    (set! (array-ref names 1) "stdout")
    (edge! (&mut g) text 4 puts r-plt32 -4)
    (edge! (&mut g) text 12 puts r-rex-gotpcrelx -4)
    (edge! (&mut g) text 20 start r-pc32 -4)
    (edge! (&mut g) text 28 out r-rex-gotpcrelx -4)
    (edge! (&mut g) data 0 puts r-64 0)
    (edge! (&mut g) data 8 start r-64 0)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 2)
      (& (selection (& names)))
      (& (pie-plan))
      "_start")))

;; A DSO exporting `api`, which calls `puts`.
(define (link-dso [plan : loader.LoaderPlan]) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [_api : i64 (symbol! (&mut g) "api" text 16 2)]
    [puts : i64 (symbol! (&mut g) "puts" graph.undefined 0 0)]
    [names : (__tl_dyn-array String) (__tl_make-array String 1)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (set! (array-ref names 0) "puts")
    (edge! (&mut g) text 4 puts r-plt32 -4)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Dso)
          false
          true
          (bind.ExportAll)
          (__tl_make-array String 0)))
      (slice-view rows 0 1)
      (& (selection (& names)))
      (& plan)
      "")))

(define (section-of [i : (& r image.DynamicImage)] [name : (& str)]) : image.ImageSection
  (for [k (iterator.range 0 (array-length i.sections))]
    (let
      [s : (& r image.ImageSection) (& (array-ref i.sections k))]
      (when
        (string.eq (& s.name) name)
        (return
          (image.ImageSection
            (string.copy (& s.name))
            s.kind
            s.flags
            s.address
            s.offset
            s.size
            s.link
            s.info
            s.alignment
            s.entry-size)))))
  (test.assert-true false (string.copy name))
  (image.ImageSection "" 0 0 0 0 0 0 0 0 0))

(define (has-section? [i : (& image.DynamicImage)] [name : (& str)]) : bool
  (any? [k (iterator.range 0 (array-length i.sections))]
    (string.eq (& (array-ref i.sections k).name) name)))

(define (bytes-of [data : (& (__tl_dyn-array u8))] [offset : i64] [size : i64]) : (__tl_dyn-array
    u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 size)]
    (for [k (iterator.range 0 size)]
      (set! (array-ref out k) (array-ref data (+ offset k))))
    out))

;; Whether the NUL-terminated string at `at` is `name`.
(define (name-at? [data : (& (__tl_dyn-array u8))] [at : i64] [name : (& str)]) : bool
  (let
    [n : i64 (string.string-length name)]
    (and
      (all? [k (iterator.range 0 n)]
        (=
          (cast (array-ref data (+ at k)) : i64)
          (cast (string.char-at name k) : i64)))
      (= (array-ref data (+ at n)) (cast 0 : u8)))))

(define (dynamic-value [i : (& image.DynamicImage)] [tag : i64]) : i64
  (for [k (iterator.range 0 (array-length i.dynamic))]
    (when
      (= (array-ref i.dynamic k).tag tag)
      (return (cast (array-ref i.dynamic k).value : i64))))
  -1)

(define (segment-types [i : (& image.DynamicImage)]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 (array-length i.segments))]
    (for [k (iterator.range 0 (array-length i.segments))]
      (set!
        (array-ref out k)
        (loader.segment-type (array-ref i.segments k).segment)))
    out))

(define (find-relocation
  [rows : (& (__tl_dyn-array image.DynamicRelocation))]
  [kind : i64]) : i64
  (for [k (iterator.range 0 (array-length rows))]
    (when (= (array-ref rows k).kind kind) (return k)))
  -1)

;; The row of `kind` whose symbol is (`same`) or is not `symbol`, or -1.
(define (symbol-relocation
  [rows : (& (__tl_dyn-array image.DynamicRelocation))]
  [kind : i64]
  [symbol : i64]
  [same : bool]) : i64
  (for [k (iterator.range 0 (array-length rows))]
    (when
      (and
        (= (array-ref rows k).kind kind)
        (= (= (array-ref rows k).symbol symbol) same))
      (return k)))
  -1)

(define (pc32-at [data : (& (__tl_dyn-array u8))] [place : i64]) : i64
  (let
    [raw : i64 (le.read-u32 data place)]
    (if (>= raw 2147483648)
      (- raw 4294967296)
      raw)))

(test
  dynamic-image-pie-headers-and-loader-tables
  (match (link-pie)
    [(Ok i)
      (let
        [interp : image.ImageSection (section-of (& i) ".interp")]
        [dyn : image.ImageSection (section-of (& i) ".dynamic")]
        [got-plt : image.ImageSection (section-of (& i) ".got.plt")]
        [types : (__tl_dyn-array i64) (segment-types (& i))]
        [check : dynamic.DynamicCheck
          (dynamic.new-check (& (dynamic.default-limits)))]
        [dynstr : image.ImageSection (section-of (& i) ".dynstr")]
        (test.assert-i64-eq (le.read-u16 (& i.bytes) 16) 3 "ET_DYN")
        (test.assert-true
          (name-at? (& i.bytes) interp.offset "/lib64/ld-linux-x86-64.so.2")
          ".interp holds the interpreter")
        (test.assert-i64-eq interp.size 28 ".interp size")
        ;; PHDR, INTERP, then the loads; PT_INTERP before every PT_LOAD.
        (test.assert-i64-eq (array-ref types 0) loader.pt-phdr "PHDR first")
        (test.assert-i64-eq
          (array-ref types 1)
          loader.pt-interp
          "INTERP second")
        (test.assert-i64-eq (array-ref types 2) loader.pt-load "then LOAD")
        (for [k (iterator.range 0 (array-length i.segments))]
          (let
            [s : (& i image.ImageSegment) (& (array-ref i.segments k))]
            (when
              (= (loader.segment-type s.segment) loader.pt-dynamic)
              (test.assert-i64-eq
                s.address
                dyn.address
                "PT_DYNAMIC covers .dynamic")
              (test.assert-i64-eq s.file-size dyn.size "PT_DYNAMIC size"))
            (when
              (= (loader.segment-type s.segment) loader.pt-gnu-relro)
              (test.assert-i64-eq
                s.address
                dyn.address
                "RELRO starts at .dynamic")
              (test.assert-true
                (>=
                  (+ s.address s.memory-size)
                  (+ got-plt.address got-plt.size))
                "RELRO covers .got.plt")
              (test.assert-i64-eq
                (% (+ s.address s.memory-size) 4096)
                0
                "RELRO ends on a page"))))
        ;; .dynamic decodes to the typed rows.
        (let
          [decoded : (__tl_dyn-array dynamic.DynamicEntry)
            (dynamic.decode-dynamic
              (& i.bytes)
              dyn.offset
              dyn.size
              (&mut check))]
          (test.assert-true check.ok "decode .dynamic")
          (test.assert-i64-eq
            (array-length decoded)
            (array-length i.dynamic)
            "rows")
          (for [k (iterator.range 0 (array-length decoded))]
            (test.assert-i64-eq
              (array-ref decoded k).tag
              (array-ref i.dynamic k).tag
              "tag order")))
        (test.assert-i64-eq
          (array-ref i.dynamic 0).tag
          dynamic.dt-needed
          "DT_NEEDED first")
        (test.assert-true
          (name-at?
            (& i.bytes)
            (+ dynstr.offset (dynamic-value (& i) dynamic.dt-needed))
            "libc.so.6")
          "DT_NEEDED names libc.so.6")
        (test.assert-true
          (name-at?
            (& i.bytes)
            (+ dynstr.offset (dynamic-value (& i) dynamic.dt-runpath))
            "$ORIGIN/lib")
          "DT_RUNPATH")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-soname)
          -1
          "no DT_SONAME")
        (test.assert-i64-eq (dynamic-value (& i) dynamic.dt-debug) 0 "DT_DEBUG")
        (test.assert-i64-eq (dynamic-value (& i) dynamic.dt-flags) 8 "BIND_NOW")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-flags-1)
          134217729
          "NOW | PIE")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-strtab)
          dynstr.address
          "DT_STRTAB")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-pltgot)
          got-plt.address
          "DT_PLTGOT")
        (test.assert-i64-eq
          (le.read-u64 (& i.bytes) got-plt.offset)
          dyn.address
          ".got.plt[0] is _DYNAMIC"))]
    [(Err why) (test.assert-owned-string-eq why "" "link PIE")]))

(test
  dynamic-image-pie-symbols-hash-and-versions
  (match (link-pie)
    [(Ok i)
      (let
        [dynsym : image.ImageSection (section-of (& i) ".dynsym")]
        [dynstr : image.ImageSection (section-of (& i) ".dynstr")]
        [hash : image.ImageSection (section-of (& i) ".gnu.hash")]
        [versym : image.ImageSection (section-of (& i) ".gnu.version")]
        [verneed : image.ImageSection (section-of (& i) ".gnu.version_r")]
        [check : dynamic.DynamicCheck
          (dynamic.new-check (& (dynamic.default-limits)))]
        [count : i64 (array-length i.symbols)]
        (test.assert-i64-eq dynsym.size (* count 24) ".dynsym size")
        (test.assert-i64-eq dynsym.link 4 ".dynsym links .dynstr")
        (let
          [rows : (__tl_dyn-array dynamic.DynamicSymbol)
            (dynamic.decode-dynsym (& i.bytes) dynsym.offset count (&mut check))]
          (test.assert-true check.ok "decode .dynsym")
          (for [k (iterator.range 1 count)]
            (let
              [row : (& rows dynamic.DynamicSymbol) (& (array-ref rows k))]
              [typed : (& i image.ImageSymbol) (& (array-ref i.symbols k))]
              (test.assert-i64-eq row.name typed.symbol.name "name offset")
              (test.assert-true
                (name-at? (& i.bytes) (+ dynstr.offset row.name) (& typed.name))
                (string.copy (& typed.name)))
              (cond
                [(string.eq (& typed.name) "puts")
                  (test.assert-i64-eq row.section 0 "puts undefined")
                  (test.assert-i64-eq row.info 18 "puts GLOBAL FUNC")
                  (test.assert-i64-eq typed.version 2 "puts@GLIBC_2.2.5")]
                [(string.eq (& typed.name) "stdout")
                  (test.assert-i64-eq row.section 0 "stdout undefined")
                  (test.assert-i64-eq row.info 17 "stdout GLOBAL OBJECT")
                  (test.assert-i64-eq typed.version 2 "stdout@GLIBC_2.2.5")]
                [else (test.assert-true false "unexpected .dynsym row")]))))
        ;; Nothing is defined: every row is an import and none is hashed.
        (test.assert-i64-eq
          (le.read-u32 (& i.bytes) hash.offset)
          1
          "one bucket")
        (test.assert-i64-eq
          (le.read-u32 (& i.bytes) (+ hash.offset 4))
          count
          "symoffset")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-gnu-hash)
          hash.address
          "DT_GNU_HASH")
        ;; .gnu.version and .gnu.version_r decode against .dynstr.
        (match (versions.decode
          (&
            (versions.DecodeRequest
              (versions.VersionBytes
                (bytes-of (& i.bytes) versym.offset versym.size)
                (__tl_make-array u8 0)
                (bytes-of (& i.bytes) verneed.offset verneed.size))
              (bytes-of (& i.bytes) dynstr.offset dynstr.size)
              count
              0
              1
              false
              (versions.default-limits))))
          [(Ok v)
            (test.assert-i64-eq v.needs.records.len 1 "one Verneed")
            (test.assert-true
              (name-at?
                (& i.bytes)
                (+ dynstr.offset (array-ref v.needs.records.slots 0).file)
                "libc.so.6")
              "Verneed file")
            (test.assert-i64-eq
              (array-ref (array-ref v.needs.records.slots 0).aux.slots 0).index
              2
              "Vernaux index")
            (for [k (iterator.range 0 count)]
              (test.assert-i64-eq
                (cast (array-ref v.symbols k) : i64)
                (array-ref i.symbols k).version
                "versym row"))]
          [(Err why)
            (test.assert-owned-string-eq why.field "" "decode versions")])
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-verneednum)
          1
          "DT_VERNEEDNUM"))]
    [(Err why) (test.assert-owned-string-eq why "" "link PIE")]))

(test
  dynamic-image-pie-relocations-got-and-plt
  (match (link-pie)
    [(Ok i)
      (let
        [text : image.ImageSection (section-of (& i) ".text")]
        [data : image.ImageSection (section-of (& i) ".data")]
        [plt : image.ImageSection (section-of (& i) ".plt")]
        [got : image.ImageSection (section-of (& i) ".got")]
        [got-plt : image.ImageSection (section-of (& i) ".got.plt")]
        [rela : image.ImageSection (section-of (& i) ".rela.dyn")]
        [rela-plt : image.ImageSection (section-of (& i) ".rela.plt")]
        [relative : i64 (find-relocation (& i.relocations) image.r-relative)]
        [symbolic : i64 (find-relocation (& i.relocations) image.r-64)]
        [puts : i64 (array-ref i.plt-relocations 0).symbol]
        [glob-dat : i64
          (symbol-relocation (& i.relocations) image.r-glob-dat puts true)]
        [stdout-slot : i64
          (array-ref
            i.relocations
            (symbol-relocation (& i.relocations) image.r-glob-dat puts false)).offset]
        [puts-slot : i64 (array-ref i.relocations glob-dat).offset]
        (test.assert-i64-eq (array-length i.relocations) 4 ".rela.dyn rows")
        (test.assert-i64-eq rela.size 96 ".rela.dyn size")
        (test.assert-i64-eq
          (array-ref i.relocations relative).offset
          (+ data.address 8)
          "RELATIVE place")
        (test.assert-i64-eq
          (array-ref i.relocations relative).addend
          text.address
          "RELATIVE addend")
        (test.assert-i64-eq
          (array-ref i.relocations symbolic).offset
          data.address
          "R_X86_64_64 place")
        (test.assert-true (>= glob-dat 0) "GLOB_DAT for puts")
        (test.assert-i64-eq
          (+ (bit-xor (- puts-slot got.address) 8) got.address)
          stdout-slot
          "puts and stdout take the two GOT slots")
        (test.assert-i64-eq
          (find-relocation (& i.relocations) image.r-copy)
          -1
          "no copy relocation")
        ;; The encoded rows match the typed rows.
        (for [k (iterator.range 0 (array-length i.relocations))]
          (let
            [r : (& i image.DynamicRelocation) (& (array-ref i.relocations k))]
            [at : i64 (+ rela.offset (* k 24))]
            (test.assert-i64-eq
              (le.read-u64 (& i.bytes) at)
              r.offset
              "r_offset")
            (test.assert-i64-eq
              (le.read-u64 (& i.bytes) (+ at 8))
              (bit-or (shl r.symbol 32) r.kind)
              "r_info")
            (test.assert-i64-eq
              (le.read-u64 (& i.bytes) (+ at 16))
              r.addend
              "r_addend")))
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-relasz)
          rela.size
          "DT_RELASZ")
        ;; One JUMP_SLOT in .got.plt after the three reserved slots.
        (test.assert-i64-eq (array-length i.plt-relocations) 1 ".rela.plt rows")
        (test.assert-i64-eq rela-plt.size 24 ".rela.plt size")
        (test.assert-i64-eq
          (array-ref i.plt-relocations 0).kind
          image.r-jump-slot
          "JUMP_SLOT")
        (test.assert-i64-eq
          (array-ref i.plt-relocations 0).offset
          (+ got-plt.address 24)
          "JUMP_SLOT slot")
        (test.assert-owned-string-eq
          (string.copy (& (array-ref i.symbols puts).name))
          "puts"
          "JUMP_SLOT and GLOB_DAT name puts")
        ;; PLT entry 1 jumps through its slot; the call reaches the entry.
        (test.assert-i64-eq plt.size 32 "PLT0 and one entry")
        (test.assert-i64-eq
          (le.read-u16 (& i.bytes) (+ plt.offset 16))
          9727
          "jmp *disp(%rip)")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ plt.offset 18))
          (- (+ got-plt.address 24) (+ plt.address 22))
          "PLT entry slot")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 4))
          (- (+ plt.address 16) (+ text.address 8))
          "PLT32 reaches the PLT entry")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 12))
          (- puts-slot (+ text.address 16))
          "GOTPCRELX reaches the GOT slot")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 20))
          (- text.address (+ text.address 24))
          "local PC32")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 28))
          (- stdout-slot (+ text.address 32))
          "stdout's GOT slot")
        (test.assert-i64-eq
          (le.read-u64 (& i.bytes) (+ data.offset 8))
          text.address
          "RELATIVE field holds the address"))]
    [(Err why) (test.assert-owned-string-eq why "" "link PIE")]))

;; A dynamic ET_EXEC of non-PIC code at GNU ld's fixed base: `_start` calls
;; `puts` through the PLT, holds its own address as R_X86_64_32S and `puts`'s
;; as R_X86_64_32 (a canonical PLT entry); .data holds `_start` and `puts`
;; (R_X86_64_64).
(define (link-exec) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [data : i64 (section! (&mut g) ".data" input.data 16)]
    [start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [puts : i64 (symbol! (&mut g) "puts" graph.undefined 0 0)]
    [names : (__tl_dyn-array String) (__tl_make-array String 1)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (set! (array-ref names 0) "puts")
    (edge! (&mut g) text 4 puts r-plt32 -4)
    (edge! (&mut g) text 12 start 11 0)
    (edge! (&mut g) text 20 puts 10 0)
    (edge! (&mut g) data 0 start r-64 0)
    (edge! (&mut g) data 8 puts r-64 0)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.DynamicExec)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 1)
      (& (selection (& names)))
      (&
        (loader.LoaderPlan
          true
          (bind.DynamicExec)
          "/lib64/ld-linux-x86-64.so.2"
          ""
          ""
          dynamic.df-bind-now
          dynamic.df-1-now
          true
          true
          (loader.executable-segments true)))
      "_start")))

(test
  dynamic-image-exec-fixed-base
  (match (link-exec)
    [(Ok i)
      (let
        [base : i64 layout.image-base]
        [text : image.ImageSection (section-of (& i) ".text")]
        [data : image.ImageSection (section-of (& i) ".data")]
        [plt : image.ImageSection (section-of (& i) ".plt")]
        [puts : i64 (array-ref i.plt-relocations 0).symbol]
        [symbolic : i64 (find-relocation (& i.relocations) image.r-64)]
        (test.assert-i64-eq (le.read-u16 (& i.bytes) 16) 2 "ET_EXEC")
        (test.assert-i64-eq
          text.address
          (+ base text.offset)
          "address = base + offset")
        (test.assert-i64-eq i.entry text.address "entry")
        (test.assert-i64-eq (le.read-u64 (& i.bytes) 24) text.address "e_entry")
        (test.assert-i64-eq
          (array-ref i.segments 0).address
          (+ base (array-ref i.segments 0).offset)
          "PT_PHDR address = base + offset")
        (test.assert-i64-eq
          (le.read-u32 (& i.bytes) (+ text.offset 12))
          text.address
          "R_X86_64_32S resolves at link time")
        (test.assert-i64-eq
          (le.read-u32 (& i.bytes) (+ text.offset 20))
          (+ plt.address 16)
          "R_X86_64_32 reaches the canonical PLT entry")
        (test.assert-i64-eq
          (cast (array-ref i.symbols puts).symbol.value : i64)
          (+ plt.address 16)
          "puts's .dynsym value is its PLT entry")
        (test.assert-i64-eq
          (le.read-u64 (& i.bytes) data.offset)
          text.address
          "a local word holds the address")
        (test.assert-i64-eq
          (find-relocation (& i.relocations) image.r-relative)
          -1
          "no RELATIVE row")
        (test.assert-i64-eq
          (array-ref i.relocations symbolic).offset
          (+ data.address 8)
          "R_X86_64_64 place is an address")
        (test.assert-i64-eq
          (bit-and
            (dynamic-value (& i) dynamic.dt-flags-1)
            (cast dynamic.df-1-pie : i64))
          0
          "no DF_1_PIE")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-symtab)
          (section-of (& i) ".dynsym").address
          "DT_SYMTAB is an address"))]
    ;; `link!` returns only an image the validator accepts as ET_EXEC.
    [(Err why) (test.assert-owned-string-eq why "" "link ET_EXEC")]))

(test
  dynamic-image-identical-links-identical-bytes
  (match (link-pie)
    [(Ok a)
      (match (link-pie)
        [(Ok b)
          (test.assert-i64-eq
            (array-length a.bytes)
            (array-length b.bytes)
            "same size")
          (test.assert-true
            (all? [k (iterator.range 0 (array-length a.bytes))]
              (= (array-ref a.bytes k) (array-ref b.bytes k)))
            "same bytes")]
        [(Err why) (test.assert-owned-string-eq why "" "second link")])]
    [(Err why) (test.assert-owned-string-eq why "" "first link")]))

(test
  dynamic-image-dso
  (match (link-dso (dso-plan))
    [(Ok i)
      (let
        [dynstr : image.ImageSection (section-of (& i) ".dynstr")]
        [text : image.ImageSection (section-of (& i) ".text")]
        [types : (__tl_dyn-array i64) (segment-types (& i))]
        [hash : image.ImageSection (section-of (& i) ".gnu.hash")]
        (test.assert-false (has-section? (& i) ".interp") "no .interp")
        (test.assert-false
          (any? [k (iterator.range 0 (array-length types))]
            (= (array-ref types k) loader.pt-interp))
          "no PT_INTERP")
        (test.assert-i64-eq
          (array-ref types 0)
          loader.pt-load
          "a DSO starts with PT_LOAD")
        (test.assert-i64-eq i.entry 0 "no entry")
        (test.assert-true
          (name-at?
            (& i.bytes)
            (+ dynstr.offset (dynamic-value (& i) dynamic.dt-soname))
            "libdemo.so.1")
          "DT_SONAME")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-debug)
          -1
          "no DT_DEBUG")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-flags-1)
          1
          "NOW without PIE")
        ;; `api` is the one hashed row, defined in .text.
        (test.assert-i64-eq
          (le.read-u32 (& i.bytes) (+ hash.offset 4))
          (- (array-length i.symbols) 1)
          "symoffset")
        (let
          [api : (& i image.ImageSymbol)
            (& (array-ref i.symbols (- (array-length i.symbols) 1)))]
          (test.assert-owned-string-eq
            (string.copy (& api.name))
            "api"
            "exported api")
          (test.assert-i64-eq
            (cast api.symbol.value : i64)
            (+ text.address 16)
            "api address")
          (test.assert-i64-eq api.version 1 "a definition is global")))]
    [(Err why) (test.assert-owned-string-eq why "" "link DSO")]))

(test
  dynamic-image-static-plan-has-no-dynamic-tables
  (match (link-dso (loader.static-plan))
    [(Ok _) (test.assert-true false "static loader plan accepted")]
    [(Err why)
      (test.assert-true (string.contains (& why) "loader plan is static") why)]))

;; A PIE reading libc's `stdout` PC-relatively, so it is copied into .bss.
(define (link-copy-pie) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [_start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [out : i64 (symbol! (&mut g) "stdout" graph.undefined 0 0)]
    [names : (__tl_dyn-array String) (__tl_make-array "puts" "stdout")]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (edge! (&mut g) text 4 out r-pc32 -4)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 2)
      (& (selection (& names)))
      (& (pie-plan))
      "_start")))

(define (pie-policy) : validate.Policy
  (validate.Policy
    (validate.Pie)
    "/lib64/ld-linux-x86-64.so.2"
    (__tl_make-array "libc.so.6")
    (validate.ExactRunpath "$ORIGIN/lib")
    true
    true))

;; The first diagnostic of `bytes` under the PIE policy, or "".
(define (first-reason [bytes : (& (__tl_dyn-array u8))]) : String
  (let
    [report : validate.Report (validate.validate bytes (& (pie-policy)))]
    (if (= report.count 0)
      ""
      (validate.reason-name (& (array-ref report.items 0).reason)))))

(test
  dynamic-image-copy-relocation-validated
  (match (link-copy-pie)
    [(Ok i)
      (let
        [text : image.ImageSection (section-of (& i) ".text")]
        [bss : image.ImageSection (section-of (& i) ".bss")]
        [dynamic-section : image.ImageSection (section-of (& i) ".dynamic")]
        [rela : image.ImageSection (section-of (& i) ".rela.dyn")]
        [dynsym : image.ImageSection (section-of (& i) ".dynsym")]
        [k : i64 (find-relocation (& i.relocations) image.r-copy)]
        [row : i64 (+ rela.offset (* k 24))]
        [symbol : i64 (array-ref i.relocations k).symbol]
        (test.assert-true (>= k 0) "COPY row")
        (test.assert-i64-eq
          (array-ref i.relocations k).offset
          bss.address
          "COPY place")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 4))
          (- bss.address (+ text.address 8))
          "PC32 reaches the copy")
        (test.assert-i64-eq
          (cast (array-ref i.symbols symbol).symbol.size : i64)
          8
          "copy sized by the provider")
        (test.assert-i64-eq
          (array-ref i.symbols symbol).version
          2
          "copy keeps its version")
        ;; Accepted as written; each mutation is rejected.
        (test.assert-owned-string-eq
          (first-reason (& i.bytes))
          ""
          "COPY accepted")
        (let
          [into-relro : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          [no-size : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          [no-symbol : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          [huge : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          (le.set-u64! (&mut into-relro) row dynamic-section.address)
          (le.set-u64! (&mut no-size) (+ (+ dynsym.offset (* symbol 24)) 16) 0)
          (le.set-u64! (&mut no-symbol) (+ row 8) image.r-copy)
          (le.set-u64!
            (&mut huge)
            (+ (+ dynsym.offset (* symbol 24)) 16)
            1048576)
          (test.assert-owned-string-eq
            (first-reason (& into-relro))
            "relocation target not writable data"
            "COPY into RELRO")
          (test.assert-owned-string-eq
            (first-reason (& no-size))
            "malformed relocation table"
            "COPY of a zero-size symbol")
          (test.assert-owned-string-eq
            (first-reason (& no-symbol))
            "malformed relocation table"
            "COPY without a symbol")
          (test.assert-owned-string-eq
            (first-reason (& huge))
            "relocation target not writable data"
            "COPY past the writable segment")))]
    [(Err why) (test.assert-owned-string-eq why "" "link copy PIE")]))

;; Whether `report` names `reason`.
(define (reports? [report : (& validate.Report)] [reason : (& str)]) : bool
  (any? [k (iterator.range 0 report.count)]
    (string.eq
      (& (validate.reason-name (& (array-ref report.items k).reason)))
      reason)))

(define (dso-policy) : validate.Policy
  (validate.Policy
    (validate.Shared)
    "/lib64/ld-linux-x86-64.so.2"
    (__tl_make-array "libc.so.6")
    (validate.ExactRunpath "$ORIGIN/lib")
    true
    true))

;; R_X86_64_COPY is executable-only: the copy PIE's rows are rejected under
;; the Shared policy, and the same bytes with the row made R_X86_64_NONE are
;; not.
(test
  dynamic-image-copy-rejected-for-shared-objects
  (match (link-copy-pie)
    [(Ok i)
      (let
        [rela : image.ImageSection (section-of (& i) ".rela.dyn")]
        [k : i64 (find-relocation (& i.relocations) image.r-copy)]
        [none : (__tl_dyn-array u8)
          (bytes-of (& i.bytes) 0 (array-length i.bytes))]
        (test.assert-true (>= k 0) "COPY row")
        (le.set-u64! (&mut none) (+ (+ rela.offset (* k 24)) 8) 0)
        (test.assert-owned-string-eq
          (first-reason (& i.bytes))
          ""
          "COPY accepted for a PIE")
        (test.assert-true
          (reports?
            (& (validate.validate (& i.bytes) (& (dso-policy))))
            "malformed relocation table")
          "COPY rejected for a shared object")
        (test.assert-false
          (reports?
            (& (validate.validate (& none) (& (dso-policy))))
            "malformed relocation table")
          "only the COPY row is rejected"))]
    [(Err why) (test.assert-owned-string-eq why "" "link copy PIE")]))

;; A PIE loading the hidden undefined weak `hook` and the local `_start`
;; through the GOT, as clang emits for `if (hook) hook();` under -fPIC.
(define (link-weak-got-pie) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [hook : i64 g.symbols.len]
    [names : (__tl_dyn-array String) (__tl_make-array "puts" "stdout")]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (match (graph.add-symbol!
      (&mut g)
      (graph.LinkSymbol
        "hook"
        graph.undefined
        0
        true
        true
        false
        false
        (bit-or 32 2)
        2
        0))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add hook")])
    (edge! (&mut g) text 4 hook r-rex-gotpcrelx -4)
    (edge! (&mut g) text 12 start r-rex-gotpcrelx -4)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 2)
      (& (selection (& names)))
      (& (pie-plan))
      "_start")))

;; The GOT slot an instruction's 32-bit displacement at `place` reaches.
(define (got-slot
  [i : (& image.DynamicImage)]
  [text : (& image.ImageSection)]
  [place : i64]) : i64
  (+ (+ (+ text.address place) 4) (pc32-at (& i.bytes) (+ text.offset place))))

(define (relocation-at
  [rows : (& (__tl_dyn-array image.DynamicRelocation))]
  [offset : i64]) : i64
  (for [k (iterator.range 0 (array-length rows))]
    (when (= (array-ref rows k).offset offset) (return k)))
  -1)

(test
  dynamic-image-undefined-weak-got-slot-is-zero
  (match (link-weak-got-pie)
    [(Ok i)
      (let
        [text : image.ImageSection (section-of (& i) ".text")]
        [got : image.ImageSection (section-of (& i) ".got")]
        [hook-slot : i64 (got-slot (& i) (& text) 4)]
        [start-slot : i64 (got-slot (& i) (& text) 12)]
        (test.assert-true
          (and
            (>= hook-slot got.address)
            (< hook-slot (+ got.address got.size)))
          "hook keeps a GOT slot")
        (test.assert-i64-eq
          (le.read-u64 (& i.bytes) (+ got.offset (- hook-slot got.address)))
          0
          "an undefined weak slot holds 0")
        (test.assert-i64-eq
          (relocation-at (& i.relocations) hook-slot)
          -1
          "no relocation rebases the undefined weak slot")
        (let
          [k : i64 (relocation-at (& i.relocations) start-slot)]
          (test.assert-true (>= k 0) "the local slot is relocated")
          (test.assert-i64-eq
            (array-ref i.relocations k).kind
            image.r-relative
            "the local slot takes RELATIVE")
          (test.assert-i64-eq
            (array-ref i.relocations k).addend
            text.address
            "RELATIVE addend is _start"))
        (test.assert-owned-string-eq
          (first-reason (& i.bytes))
          ""
          "validator accepts the image"))]
    [(Err why) (test.assert-owned-string-eq why "" "link weak GOT PIE")]))

;; Copies of `small` (8 bytes, st_value 8-aligned) and `vec` (32 bytes,
;; st_value 256-aligned): each copy keeps its provider's alignment.
(define (link-aligned-copy-pie) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [_start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [small : i64 (symbol! (&mut g) "small" graph.undefined 0 0)]
    [vec : i64 (symbol! (&mut g) "vec" graph.undefined 0 0)]
    [names : (__tl_dyn-array String) (__tl_make-array "small" "vec")]
    [rows : (__tl_dyn-array bind.Provider)
      (__tl_make-array
        (bind.Provider
          "small"
          0
          true
          bind.provider-object
          8
          false
          false
          1
          20
          8
          "")
        (bind.Provider
          "vec"
          0
          true
          bind.provider-object
          32
          false
          false
          2
          20
          4352
          ""))]
    (edge! (&mut g) text 4 small r-pc32 -4)
    (edge! (&mut g) text 12 vec r-pc32 -4)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 2)
      (& (selection (& names)))
      (& (pie-plan))
      "_start")))

(test
  dynamic-image-copy-keeps-provider-alignment
  (match (link-aligned-copy-pie)
    [(Ok i)
      (let
        [text : image.ImageSection (section-of (& i) ".text")]
        [bss : image.ImageSection (section-of (& i) ".bss")]
        [small : i64
          (+ (+ text.address 8) (pc32-at (& i.bytes) (+ text.offset 4)))]
        [vec : i64
          (+ (+ text.address 16) (pc32-at (& i.bytes) (+ text.offset 12)))]
        (test.assert-i64-eq (bit-and small 7) 0 "small is 8-aligned")
        (test.assert-i64-eq (bit-and vec 255) 0 "vec is 256-aligned")
        (test.assert-true (>= bss.alignment 256) ".bss carries the alignment")
        (test.assert-true
          (or (>= small (+ vec 32)) (>= vec (+ small 8)))
          "copies do not overlap")
        (test.assert-owned-string-eq
          (first-reason (& i.bytes))
          ""
          "validator accepts the image"))]
    [(Err why) (test.assert-owned-string-eq why "" "link aligned copy PIE")]))

;; A copy of `stdout` whose DSO alias `_IO_stdout` (same address) is defined
;; at `version`: the alias takes that version when selection recorded it,
;; and an unrecorded version fails rather than leaving the alias unversioned.
(define (link-copy-alias-pie [version : (& str)]) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 16)]
    [_start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [stdout : i64 (symbol! (&mut g) "stdout" graph.undefined 0 0)]
    [names : (__tl_dyn-array String) (__tl_make-array "stdout")]
    [rows : (__tl_dyn-array bind.Provider)
      (__tl_make-array
        (bind.Provider
          "stdout"
          0
          true
          bind.provider-object
          8
          false
          false
          1
          20
          128
          "")
        (bind.Provider
          "_IO_stdout"
          0
          false
          bind.provider-object
          8
          false
          false
          2
          20
          128
          (string.copy version)))]
    (edge! (&mut g) text 4 stdout r-pc32 -4)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 2)
      (& (selection (& names)))
      (& (pie-plan))
      "_start")))

(test
  dynamic-image-copy-alias-version
  (match (link-copy-alias-pie "GLIBC_2.2.5")
    [(Ok i)
      (test.assert-owned-string-eq
        (first-reason (& i.bytes))
        ""
        "validator accepts the image")]
    [(Err why) (test.assert-owned-string-eq why "" "recorded alias version")])
  (match (link-copy-alias-pie "GLIBC_9.9")
    [(Ok _) (test.assert-true false "an unrecorded alias version linked")]
    [(Err why)
      (test.assert-owned-string-eq
        why
        "dynamic image: copy alias `_IO_stdout` is defined at version GLIBC_9.9 of libc.so.6, which selection did not record"
        "unrecorded alias version")]))

;; #11280: a gcc object with default unwind tables, GNU SFrame v3 and TLS
;; (tests/fixtures/elf-dynamic-image) links into a DSO through the real input
;; path: the merged .eh_frame behind a sorted .eh_frame_hdr (PT_GNU_EH_FRAME),
;; the merged .sframe (PT_GNU_SFRAME) and PT_TLS. Without its header the
;; image is rejected.
(test
  dynamic-image-dso-carries-unwind-sframe-and-tls
  (let
    [g : graph.Graph (graph.new)]
    [groups : names.Map (names.with-capacity 8)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (match (input.add-object! (&mut g) (&mut groups) (& tls-lib-sframe) true)
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "read the object")])
    (graph.resolve-winners! (&mut g))
    (match (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Dso)
          false
          false
          (bind.ExportAll)
          (__tl_make-array String 0)))
      (slice-view rows 0 0)
      (& (selection (& (__tl_make-array String 0))))
      (& (dso-plan))
      "")
      [(Ok i)
        (let
          [hdr : image.ImageSection (section-of (& i) ".eh_frame_hdr")]
          [frames : image.ImageSection (section-of (& i) ".eh_frame")]
          [sframe : image.ImageSection (section-of (& i) ".sframe")]
          [eh : i64 (segment-of (& i) image.pt-gnu-eh-frame)]
          [table : i64 (segment-of (& i) image.pt-gnu-sframe)]
          [missing : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          [policy : validate.Policy
            (validate.Policy
              (validate.Shared)
              ""
              (__tl_make-array "libc.so.6")
              (validate.NoRunpath)
              true
              true)]
          (test.assert-true (>= (segment-of (& i) 7) 0) "PT_TLS")
          (test.assert-true (>= eh 0) "PT_GNU_EH_FRAME")
          (test.assert-i64-eq
            (array-ref i.segments eh).address
            hdr.address
            "PT_GNU_EH_FRAME is .eh_frame_hdr")
          (test.assert-i64-eq
            (cast (array-ref i.bytes hdr.offset) : i64)
            1
            ".eh_frame_hdr version")
          (test.assert-true
            (> (le.read-u32 (& i.bytes) (+ hdr.offset 8)) 0)
            "search table rows")
          (test.assert-true (> frames.size 0) "merged .eh_frame")
          (test.assert-true (>= table 0) "PT_GNU_SFRAME")
          (test.assert-i64-eq
            (array-ref i.segments table).address
            sframe.address
            "PT_GNU_SFRAME is .sframe")
          (test.assert-owned-string-eq
            (validate.failure-text
              (& (validate.validate (& i.bytes) (& policy))))
            ""
            "accepted")
          (le.set-u32! (&mut missing) (+ 64 (* eh 56)) 0)
          (test.assert-true
            (reports?
              (& (validate.validate (& missing) (& policy)))
              ".eh_frame without PT_GNU_EH_FRAME")
            "missing PT_GNU_EH_FRAME rejected"))]
      [(Err why) (test.assert-owned-string-eq why "" "link the DSO")])))

;; GOT/PLT lowering and relaxation (#8294) and .rela.dyn order (#8295).
(define r-gotpcrel : i64
  9)
(define r-gotoff64 : i64
  25)
(define r-gotpc32 : i64
  26)
(define r-gotpcrelx : i64
  41)

;; `link-access` targets: a default .data definition `x` (preemptible in a
;; DSO), a hidden one, libc's `stdout`, a hidden undefined weak `x`, an
;; absolute `x` and a definition in a discarded section.
(define to-local : i64
  0)
(define to-hidden : i64
  1)
(define to-import : i64
  2)
(define to-weak : i64
  3)
(define to-absolute : i64
  4)
(define to-discarded : i64
  5)
(define absolute-value : i64
  305419896)

(define (visible!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [value : i64]
  [weak : bool]
  [visibility : i64]) : i64
  (let
    [index : i64 g.symbols.len]
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        section
        value
        true
        weak
        false
        false
        (bit-or
          (if weak
            32
            16)
          1)
        visibility
        8))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add symbol")])
    index))

;; A 32-byte .text that starts with `code` and `_start`, its field at
;; `field` relocated by `kind` and `addend` against `target`.
(define (link-access
  [code : (& (__tl_dyn-array i64))]
  [field : i64]
  [kind : i64]
  [addend : i64]
  [target : i64]
  [dso : bool]) : image.ImageResult
  (link-accesses code field kind addend target dso -1))

;; `link-access` with a second edge of kind `second` (none when -1) at text
;; offset 16, addend 0, against the same target.
(define (link-accesses
  [code : (& (__tl_dyn-array i64))]
  [field : i64]
  [kind : i64]
  [addend : i64]
  [target : i64]
  [dso : bool]
  [second : i64]) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 32)]
    [text : i64 g.sections.len]
    (for [k (iterator.range 0 (array-length code))]
      (set! (array-ref bytes k) (cast (array-ref code k) : u8)))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".text" input.code 16 32 bytes -1 -1 0))
    (let
      [data : i64 (section! (&mut g) ".data" input.data 16)]
      [dropped : i64 (section! (&mut g) ".data.dropped" input.data 16)]
      [_start : i64 (symbol! (&mut g) "_start" text 0 2)]
      [x : i64
        (cond
          [(= target to-import) (symbol! (&mut g) "stdout" graph.undefined 0 0)]
          [(= target to-weak) (visible! (&mut g) "x" graph.undefined 0 true 2)]
          [(= target to-absolute)
            (visible! (&mut g) "x" graph.absolute absolute-value false 0)]
          [(= target to-discarded) (visible! (&mut g) "x" dropped 8 false 0)]
          [(= target to-hidden) (visible! (&mut g) "x" data 8 false 2)]
          [else (visible! (&mut g) "x" data 8 false 0)])]
      [names : (__tl_dyn-array String) (__tl_make-array "puts" "stdout")]
      [rows : (__tl_dyn-array bind.Provider) (providers)]
      (edge! (&mut g) text field x kind addend)
      (when (>= second 0) (edge! (&mut g) text 16 x second 0))
      (when
        (= target to-discarded)
        (graph.discard! (&mut g) dropped (gc.ComdatLoser)))
      (graph.resolve-winners! (&mut g))
      (image.link!
        (&mut g)
        (&
          (bind.Policy
            (if dso
              (bind.Dso)
              (bind.Pie))
            false
            true
            (if dso
              (bind.ExportAll)
              (bind.ExportReferenced))
            (__tl_make-array String 0)))
        (slice-view rows 0 2)
        (& (selection (& names)))
        (&
          (if dso
            (dso-plan)
            (pie-plan)))
        (if dso
          ""
          "_start")))))

;; The address a 32-bit PC-relative field at text offset `at` with `addend`
;; reaches: S from S + A - P.
(define (reach [i : (& image.DynamicImage)] [at : i64] [addend : i64]) : i64
  (let
    [text : image.ImageSection (section-of i ".text")]
    (- (+ (+ text.address at) (pc32-at (& i.bytes) (+ text.offset at))) addend)))

(define (text-bytes-are?
  [i : (& image.DynamicImage)]
  [want : (& (__tl_dyn-array i64))]
  [limit : i64]) : bool
  (let
    [text : image.ImageSection (section-of i ".text")]
    (all? [k (iterator.range 0 limit)]
      (or
        (< (array-ref want k) 0)
        (=
          (cast (array-ref i.bytes (+ text.offset k)) : i64)
          (array-ref want k))))))

;; `x`'s address in .data.
(define (x-address [i : (& image.DynamicImage)]) : i64
  (+ (section-of i ".data").address 8))

;; A relaxed access: rewritten to `want`, its field at `at` reaches `x`
;; directly, and the image has no GOT.
(define (assert-relaxed
  [result : image.ImageResult]
  [want : (& (__tl_dyn-array i64))]
  [at : i64]
  [label : String]) : unit
  (match result
    [(Ok i)
      (test.assert-true
        (text-bytes-are? (& i) want (array-length want))
        (string.copy (& label)))
      (test.assert-i64-eq
        (reach (& i) at -4)
        (x-address (& i))
        (string.copy (& label)))
      (test.assert-false (has-section? (& i) ".got") (string.copy (& label)))
      (test.assert-owned-string-eq
        (first-reason-under (& i))
        ""
        (string.copy (& label)))]
    [(Err why) (test.assert-owned-string-eq why "" label)]))

;; The validator's first diagnostic under the image's own output kind.
(define (first-reason-under [i : (& image.DynamicImage)]) : String
  (let
    [report : validate.Report
      (validate.validate
        (& i.bytes)
        (&
          (match (& i.output)
            [(bind.Dso)
              (validate.Policy
                (validate.Shared)
                ""
                (__tl_make-array "libc.so.6")
                (validate.NoRunpath)
                true
                true)]
            [_ (pie-policy)])))]
    (if (= report.count 0)
      ""
      (validate.reason-name (& (array-ref report.items 0).reason)))))

;; A kept GOT load: the opcode bytes are unchanged and the field reaches one .got
;; slot, whose address is returned (-1 on failure).
(define (kept-slot
  [result : (& image.ImageResult)]
  [want : (& (__tl_dyn-array i64))]
  [at : i64]
  [addend : i64]
  [label : String]) : i64
  (match result
    [(Ok i)
      (let
        [got : image.ImageSection (section-of i ".got")]
        [slot : i64 (reach i at addend)]
        (test.assert-true (text-bytes-are? i want at) (string.copy (& label)))
        (test.assert-i64-eq got.size 8 (string.copy (& label)))
        (test.assert-i64-eq slot got.address (string.copy (& label)))
        (test.assert-owned-string-eq
          (first-reason-under i)
          ""
          (string.copy (& label)))
        slot)]
    [(Err why)
      (test.assert-owned-string-eq (string.copy why) "" label)
      -1]))

(define (slot-value [i : (& image.DynamicImage)] [slot : i64]) : i64
  (let
    [got : image.ImageSection (section-of i ".got")]
    (le.read-u64 (& i.bytes) (+ got.offset (- slot got.address)))))

(test
  dynamic-image-got-relaxes-proven-local-forms
  (assert-relaxed
    (link-access (& (__tl_make-array 139 5)) 2 r-gotpcrelx -4 to-local false)
    (& (__tl_make-array 141 5))
    2
    "PIE mov becomes lea")
  (assert-relaxed
    (link-access
      (& (__tl_make-array 76 139 29))
      3
      r-rex-gotpcrelx
      -4
      to-local
      false)
    (& (__tl_make-array 76 141 29))
    3
    "PIE REX mov %r11 becomes lea")
  (assert-relaxed
    (link-access (& (__tl_make-array 255 21)) 2 r-gotpcrelx -4 to-local false)
    (& (__tl_make-array 103 232))
    2
    "PIE call becomes addr32 call")
  (assert-relaxed
    (link-access (& (__tl_make-array 255 37)) 2 r-gotpcrelx -4 to-local false)
    (& (__tl_make-array 233 -1 -1 -1 -1 144))
    1
    "PIE jmp becomes jmp; nop")
  (assert-relaxed
    (link-access
      (& (__tl_make-array 72 139 5))
      3
      r-rex-gotpcrelx
      -4
      to-hidden
      true)
    (& (__tl_make-array 72 141 5))
    3
    "DSO hidden mov becomes lea"))

;; Link `code` with one access and assert it kept its GOT load.
(define (kept
  [code : (__tl_dyn-array i64)]
  [at : i64]
  [kind : i64]
  [addend : i64]
  [target : i64]
  [dso : bool]
  [label : String]) : unit
  (kept-slot
    (& (link-access (& code) at kind addend target dso))
    (& code)
    at
    addend
    label)
  unit)

;; An access whose instruction or addend the relaxation cannot prove keeps
;; its GOT load byte for byte; the local slot takes R_X86_64_RELATIVE.
(test
  dynamic-image-got-keeps-unprovable-instructions
  (kept
    (__tl_make-array 72 133 5 0 0 0 0)
    3
    r-rex-gotpcrelx
    -4
    to-local
    false
    "test form")
  (kept
    (__tl_make-array 72 3 5 0 0 0 0)
    3
    r-rex-gotpcrelx
    -4
    to-local
    false
    "binop form")
  (kept
    (__tl_make-array 139 5 0 0 0 0)
    2
    r-gotpcrel
    -4
    to-local
    false
    "plain GOTPCREL")
  (kept
    (__tl_make-array 139 5 0 0 0 0)
    2
    r-gotpcrelx
    -8
    to-local
    false
    "addend other than -4")
  (kept
    (__tl_make-array 5 0 0 0 0)
    1
    r-gotpcrelx
    -4
    to-local
    false
    "opcode before the section")
  (kept
    (__tl_make-array 0 139 5 0 0 0 0)
    3
    r-rex-gotpcrelx
    -4
    to-local
    false
    "REX relocation without a REX prefix")
  (kept
    (__tl_make-array 72 255 21 0 0 0 0)
    3
    r-rex-gotpcrelx
    -4
    to-local
    false
    "REX call")
  (let
    [code : (__tl_dyn-array i64) (__tl_make-array 72 133 5 0 0 0 0)]
    [result : image.ImageResult
      (link-access (& code) 3 r-rex-gotpcrelx -4 to-local false)]
    [slot : i64 (kept-slot (& result) (& code) 3 -4 "local slot")]
    (match result
      [(Ok i)
        (let
          [k : i64 (relocation-at (& i.relocations) slot)]
          (test.assert-true (>= k 0) "the local slot is relocated")
          (test.assert-i64-eq
            (array-ref i.relocations k).kind
            image.r-relative
            "local slot RELATIVE")
          (test.assert-i64-eq
            (array-ref i.relocations k).addend
            (x-address (& i))
            "RELATIVE addend is x"))]
      [_ unit])))

;; A binding the plan cannot prove local keeps the GOT load: an import and a
;; DSO's preemptible definition take GLOB_DAT, an undefined weak slot holds
;; 0 and an absolute slot its value, neither relocated.
(test
  dynamic-image-got-keeps-unprovable-bindings
  (let
    [code : (__tl_dyn-array i64) (__tl_make-array 72 139 5 0 0 0 0)]
    [check : (-> i64 bool i64 i64 String unit)
      (lambda ([target : i64]
        [dso : bool]
        [kind : i64]
        [value : i64]
        [label : String]) : unit
        (let
          [result : image.ImageResult
            (link-access (& code) 3 r-rex-gotpcrelx -4 target dso)]
          [slot : i64
            (kept-slot (& result) (& code) 3 -4 (string.copy (& label)))]
          (match result
            [(Ok i)
              (let
                [k : i64 (relocation-at (& i.relocations) slot)]
                (if (= kind 0)
                  (begin
                    (test.assert-i64-eq k -1 (string.copy (& label)))
                    (test.assert-i64-eq
                      (slot-value (& i) slot)
                      value
                      (string.copy (& label))))
                  (begin
                    (test.assert-true (>= k 0) (string.copy (& label)))
                    (test.assert-i64-eq
                      (array-ref i.relocations k).kind
                      kind
                      (string.copy (& label)))
                    (test.assert-true
                      (> (array-ref i.relocations k).symbol 0)
                      label))))]
            [_ unit])))]
    (check to-import false image.r-glob-dat 0 "imported stdout")
    (check to-local true image.r-glob-dat 0 "preemptible DSO definition")
    (check to-weak false 0 0 "hidden undefined weak")
    (check to-absolute false 0 absolute-value "absolute symbol")))

;; Every image address is below `layout.max-image`, so a binding the plan
;; proves local is within ±2 GiB; the rewrite still refuses a displacement
;; that does not fit and leaves the instruction alone.
(test
  dynamic-image-got-relaxation-range
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 8)]
    (set! (array-ref out 0) (cast 139 : u8))
    (set! (array-ref out 1) (cast 5 : u8))
    (test.assert-true (< layout.max-image 2147483648) "image below 2 GiB")
    (test.assert-false
      (relaxation.relax! (&mut out) 2 relaxation.relax-mov 4294967296 -4)
      "out of range")
    (test.assert-i64-eq (cast (array-ref out 0) : i64) 139 "mov kept")
    (test.assert-true
      (relaxation.relax! (&mut out) 2 relaxation.relax-mov 2147483649 -4)
      "the last reachable byte")
    (test.assert-i64-eq (cast (array-ref out 0) : i64) 141 "lea")
    (test.assert-i64-eq (le.read-u32 (& out) 2) 2147483643 "displacement")))

;; A reference to a definition in a discarded section fails before output.
(test
  dynamic-image-got-discarded-target
  (match (link-access
    (& (__tl_make-array 72 139 5))
    3
    r-rex-gotpcrelx
    -4
    to-discarded
    false)
    [(Ok _) (test.assert-true false "a discarded target linked")]
    [(Err why)
      (test.assert-true
        (string.contains (& why) "reference to discarded input section")
        why)]))

;; PLT32 to a local definition is a direct call and to an import a PLT
;; entry; GOTOFF64 and GOTPC32 share one GOT base.
(test
  dynamic-image-plt32-gotoff64-gotpc32
  (match (link-access (& (__tl_make-array 232)) 1 r-plt32 -4 to-local false)
    [(Ok i)
      (test.assert-i64-eq (reach (& i) 1 -4) (x-address (& i)) "direct call")
      (test.assert-false (has-section? (& i) ".plt") "no PLT")]
    [(Err why) (test.assert-owned-string-eq why "" "local PLT32")])
  (match (link-access (& (__tl_make-array 232)) 1 r-plt32 -4 to-import false)
    [(Ok i)
      (test.assert-i64-eq
        (reach (& i) 1 -4)
        (+ (section-of (& i) ".plt").address 16)
        "call through the PLT entry")]
    [(Err why) (test.assert-owned-string-eq why "" "imported PLT32")])
  (match (link-accesses
    (& (__tl_make-array 0))
    8
    r-gotoff64
    0
    to-local
    false
    r-gotpc32)
    [(Ok i)
      (let
        [text : image.ImageSection (section-of (& i) ".text")]
        [base : i64 (reach (& i) 16 0)]
        (test.assert-i64-eq
          (le.read-u64 (& i.bytes) (+ text.offset 8))
          (- (x-address (& i)) base)
          "GOTOFF64 is S + A - GOT")
        (test.assert-owned-string-eq
          (first-reason-under (& i))
          ""
          "validator accepts GOTOFF64"))]
    [(Err why) (test.assert-owned-string-eq why "" "GOTOFF64")])
  (match (link-access (& (__tl_make-array 0)) 8 r-gotoff64 0 to-import false)
    [(Ok _) (test.assert-true false "GOTOFF64 against an import linked")]
    [(Err why)
      (test.assert-true
        (and
          (string.contains (& why) "GOT-relative offset")
          (string.contains (& why) "(offset 8)"))
        why)]))

;; A relocation the writer cannot express, and a text relocation, fail
;; before output with the type or reason, the section and the offset.
(test
  dynamic-image-unsupported-relocation-diagnostics
  (match (link-access (& (__tl_make-array 0)) 4 43 -4 to-local false)
    [(Ok _) (test.assert-true false "CODE_4_GOTPCRELX linked")]
    [(Err why)
      (test.assert-true
        (string.contains
          (& why)
          "relocation type 43 in .text at offset 4 is not supported")
        why)])
  (match (link-access (& (__tl_make-array 0)) 8 r-64 0 to-local false)
    [(Ok _) (test.assert-true false "a text relocation linked")]
    [(Err why)
      (test.assert-true
        (and
          (string.contains (& why) "text relocation")
          (string.contains (& why) "section .text")
          (string.contains (& why) "(offset 8)"))
        why)]))

;; Three opcode bytes at `at`.
(define (opcode!
  [bytes : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [rex : i64]
  [op : i64]
  [modrm : i64]) : unit
  (set! (array-ref bytes at) (cast rex : u8))
  (set! (array-ref bytes (+ at 1)) (cast op : u8))
  (set! (array-ref bytes (+ at 2)) (cast modrm : u8)))

;; .text reaches `x` twice by relaxable REX mov, `y` by a test form,
;; `stdout` twice through the GOT, `puts` twice through the PLT and once
;; through the GOT, and `_start` by PLT32; .data holds `x` (at 16, then 0)
;; and `puts` (at 8) as 64-bit words.
(define (link-mixed [plan : loader.LoaderPlan]) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 64)]
    [text : i64 g.sections.len]
    (opcode! (&mut bytes) 0 72 139 5)
    (opcode! (&mut bytes) 7 72 139 5)
    (opcode! (&mut bytes) 14 72 133 5)
    (opcode! (&mut bytes) 21 72 139 5)
    (opcode! (&mut bytes) 28 72 139 5)
    (opcode! (&mut bytes) 33 0 0 232)
    (opcode! (&mut bytes) 38 0 0 232)
    (opcode! (&mut bytes) 45 72 139 5)
    (opcode! (&mut bytes) 50 0 0 232)
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".text" input.code 16 64 bytes -1 -1 0))
    (let
      [data : i64 (section! (&mut g) ".data" input.data 32)]
      [start : i64 (symbol! (&mut g) "_start" text 0 2)]
      [x : i64 (visible! (&mut g) "x" data 24 false 0)]
      [y : i64 (visible! (&mut g) "y" data 28 false 0)]
      [puts : i64 (symbol! (&mut g) "puts" graph.undefined 0 0)]
      [out : i64 (symbol! (&mut g) "stdout" graph.undefined 0 0)]
      [names : (__tl_dyn-array String) (__tl_make-array "puts" "stdout")]
      [rows : (__tl_dyn-array bind.Provider) (providers)]
      (edge! (&mut g) text 3 x r-rex-gotpcrelx -4)
      (edge! (&mut g) text 10 x r-rex-gotpcrelx -4)
      (edge! (&mut g) text 17 y r-rex-gotpcrelx -4)
      (edge! (&mut g) text 24 out r-rex-gotpcrelx -4)
      (edge! (&mut g) text 31 out r-rex-gotpcrelx -4)
      (edge! (&mut g) text 36 puts r-plt32 -4)
      (edge! (&mut g) text 41 puts r-plt32 -4)
      (edge! (&mut g) text 48 puts r-rex-gotpcrelx -4)
      (edge! (&mut g) text 53 start r-plt32 -4)
      (edge! (&mut g) data 16 x r-64 0)
      (edge! (&mut g) data 8 puts r-64 0)
      (edge! (&mut g) data 0 x r-64 0)
      (graph.resolve-winners! (&mut g))
      (image.link!
        (&mut g)
        (&
          (bind.Policy
            (bind.Pie)
            false
            true
            (bind.ExportReferenced)
            (__tl_make-array String 0)))
        (slice-view rows 0 2)
        (& (selection (& names)))
        (& plan)
        "_start"))))

(define (lazy-pie-plan) : loader.LoaderPlan
  (loader.LoaderPlan
    true
    (bind.Pie)
    "/lib64/ld-linux-x86-64.so.2"
    ""
    "$ORIGIN/lib"
    (cast 0 : u64)
    dynamic.df-1-pie
    true
    false
    (loader.executable-segments false)))

;; One GOT slot per symbol that needs one, in the order the writer walks the
;; edges (the graph lists a section's edges last added first), none for the
;; relaxed `x`; one PLT entry for `puts`; a direct call to `_start`.
(test
  dynamic-image-got-plt-slots-match-the-plan
  (match (link-mixed (pie-plan))
    [(Ok i)
      (let
        [got : image.ImageSection (section-of (& i) ".got")]
        [plt : image.ImageSection (section-of (& i) ".plt")]
        [text : image.ImageSection (section-of (& i) ".text")]
        [data : image.ImageSection (section-of (& i) ".data")]
        (test.assert-i64-eq got.size 24 "three GOT slots")
        (test.assert-i64-eq plt.size 32 "PLT0 and one entry")
        (test.assert-i64-eq
          (section-of (& i) ".got.plt").size
          32
          "three reserved .got.plt words and one slot")
        (test.assert-i64-eq (array-length i.plt-relocations) 1 "one JUMP_SLOT")
        (test.assert-i64-eq (reach (& i) 3 -4) (+ data.address 24) "x relaxed")
        (test.assert-i64-eq (reach (& i) 10 -4) (+ data.address 24) "x again")
        (test.assert-i64-eq (reach (& i) 17 -4) (+ got.address 16) "y")
        (test.assert-i64-eq (reach (& i) 24 -4) (+ got.address 8) "stdout")
        (test.assert-i64-eq (reach (& i) 31 -4) (+ got.address 8) "shared")
        (test.assert-i64-eq (reach (& i) 36 -4) (+ plt.address 16) "puts PLT")
        (test.assert-i64-eq (reach (& i) 41 -4) (+ plt.address 16) "one entry")
        (test.assert-i64-eq (reach (& i) 48 -4) got.address "puts GOT")
        (test.assert-i64-eq (reach (& i) 53 -4) text.address "direct _start"))]
    [(Err why) (test.assert-owned-string-eq why "" "link mixed")]))

;; RELATIVE rows lead .rela.dyn by offset and DT_RELACOUNT counts them;
;; other rows follow in emission order; the bytes are those rows and repeat
;; across links. A DT_RELACOUNT past them is rejected.
(test
  dynamic-image-relative-first-and-relacount
  (match (link-mixed (pie-plan))
    [(Ok i)
      (let
        [got : image.ImageSection (section-of (& i) ".got")]
        [data : image.ImageSection (section-of (& i) ".data")]
        [rela : image.ImageSection (section-of (& i) ".rela.dyn")]
        [rows : (& i (__tl_dyn-array image.DynamicRelocation))
          (& i.relocations)]
        (test.assert-i64-eq (array-length rows) 6 "six .rela.dyn rows")
        (test.assert-i64-eq
          (array-ref rows 0).offset
          (+ got.address 16)
          "y slot")
        (test.assert-i64-eq (array-ref rows 1).offset data.address "data 0")
        (test.assert-i64-eq
          (array-ref rows 2).offset
          (+ data.address 16)
          "data 16")
        (for [k (iterator.range 0 3)]
          (test.assert-i64-eq
            (array-ref rows k).kind
            image.r-relative
            "RELATIVE first")
          (test.assert-i64-eq (array-ref rows k).symbol 0 "no symbol"))
        (test.assert-i64-eq
          (array-ref rows 3).offset
          (+ data.address 8)
          "R_X86_64_64 puts")
        (test.assert-i64-eq (array-ref rows 3).kind image.r-64 "symbolic")
        (test.assert-i64-eq (array-ref rows 4).kind image.r-glob-dat "puts")
        (test.assert-i64-eq (array-ref rows 4).offset got.address "puts slot")
        (test.assert-i64-eq (array-ref rows 5).kind image.r-glob-dat "stdout")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-relacount)
          3
          "DT_RELACOUNT")
        (for [k (iterator.range 0 (array-length rows))]
          (test.assert-i64-eq
            (le.read-u64 (& i.bytes) (+ rela.offset (* k 24)))
            (array-ref rows k).offset
            "row bytes")
          (test.assert-i64-eq
            (bit-and
              (le.read-u64 (& i.bytes) (+ rela.offset (+ (* k 24) 8)))
              4294967295)
            (array-ref rows k).kind
            "row type"))
        (match (link-mixed (pie-plan))
          [(Ok again)
            (test.assert-true
              (= (array-length again.bytes) (array-length i.bytes))
              "same size")
            (test.assert-true
              (all? [k (iterator.range 0 (array-length i.bytes))]
                (= (array-ref again.bytes k) (array-ref i.bytes k)))
              "identical bytes")]
          [(Err why) (test.assert-owned-string-eq why "" "second link")])
        (test.assert-owned-string-eq (first-reason (& i.bytes)) "" "accepted")
        (let
          [bad : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          [dyn : image.ImageSection (section-of (& i) ".dynamic")]
          (for [k (iterator.range 0 (/ dyn.size 16))]
            (when
              (=
                (le.read-u64 (& bad) (+ dyn.offset (* k 16)))
                dynamic.dt-relacount)
              (le.set-u64! (&mut bad) (+ dyn.offset (+ (* k 16) 8)) 4)))
          (test.assert-owned-string-eq
            (first-reason (& bad))
            "DT_RELACOUNT does not count leading RELATIVE rows"
            "RELACOUNT past the RELATIVE rows")))]
    [(Err why) (test.assert-owned-string-eq why "" "link mixed")]))

;; PLT0, entry 0 and the .got.plt words decode as the lazy sequences in
;; both layouts. Under NOW every JUMP_SLOT lies in PT_GNU_RELRO; lazily there
;; is no RELRO and no BIND_NOW.
(define (check-plt [i : (& image.DynamicImage)] [now : bool]) : unit
  (let
    [plt : image.ImageSection (section-of i ".plt")]
    [table : image.ImageSection (section-of i ".got.plt")]
    [dyn : image.ImageSection (section-of i ".dynamic")]
    [at : i64 plt.offset]
    [byte : (-> i64 i64)
      (lambda ([k : i64]) : i64
        (cast (array-ref i.bytes (+ at k)) : i64))]
    [slot : i64 (+ table.address 24)]
    [row : image.DynamicRelocation (array-ref i.plt-relocations 0)]
    (test.assert-true
      (and (= (byte 0) 255) (= (byte 1) 53) (= (byte 6) 255) (= (byte 7) 37))
      "PLT0 is push; jmp")
    (test.assert-i64-eq
      (+ (+ plt.address 6) (pc32-at (& i.bytes) (+ at 2)))
      (+ table.address 8)
      "PLT0 pushes .got.plt[1]")
    (test.assert-i64-eq
      (+ (+ plt.address 12) (pc32-at (& i.bytes) (+ at 8)))
      (+ table.address 16)
      "PLT0 jumps through .got.plt[2]")
    (test.assert-i64-eq (le.read-u32 (& i.bytes) (+ at 12)) 4202255 "nopl")
    (test.assert-true
      (and
        (= (byte 16) 255)
        (= (byte 17) 37)
        (= (byte 22) 104)
        (= (byte 27) 233))
      "entry is jmp; push; jmp")
    (test.assert-i64-eq
      (+ (+ plt.address 22) (pc32-at (& i.bytes) (+ at 18)))
      slot
      "entry jumps through its slot")
    (test.assert-i64-eq (le.read-u32 (& i.bytes) (+ at 23)) 0 "index 0")
    (test.assert-i64-eq
      (+ (+ plt.address 32) (pc32-at (& i.bytes) (+ at 28)))
      plt.address
      "entry falls back to PLT0")
    (test.assert-i64-eq
      (le.read-u64 (& i.bytes) table.offset)
      dyn.address
      ".got.plt[0] is _DYNAMIC")
    (test.assert-i64-eq
      (le.read-u64 (& i.bytes) (+ table.offset 24))
      (+ plt.address 22)
      "the slot starts at the push")
    (test.assert-i64-eq row.offset slot "JUMP_SLOT targets the slot")
    (test.assert-i64-eq row.kind image.r-jump-slot "JUMP_SLOT")
    (test.assert-true (> row.symbol 0) "JUMP_SLOT names puts")
    (let
      [relro : i64 (relro-index i)]
      (if now
        (begin
          (test.assert-true (>= relro 0) "NOW has RELRO")
          (when
            (>= relro 0)
            (let
              [r : image.ImageSegment (array-ref i.segments relro)]
              (test.assert-true
                (and
                  (>= slot r.address)
                  (<= (+ slot 8) (+ r.address r.memory-size)))
                "the slot is in RELRO under NOW"))))
        (begin
          (test.assert-i64-eq relro -1 "lazy has no RELRO")
          (test.assert-i64-eq
            (dynamic-value i dynamic.dt-flags)
            -1
            "no BIND_NOW"))))))

(define (relro-index [i : (& image.DynamicImage)]) : i64
  (for [k (iterator.range 0 (array-length i.segments))]
    (when
      (=
        (loader.segment-type (array-ref i.segments k).segment)
        loader.pt-gnu-relro)
      (return k)))
  -1)

(test
  dynamic-image-lazy-and-now-plt-layouts
  (match (link-mixed (pie-plan))
    [(Ok i)
      (check-plt (& i) true)
      (test.assert-owned-string-eq (first-reason (& i.bytes)) "" "NOW valid")]
    [(Err why) (test.assert-owned-string-eq why "" "NOW link")])
  (match (link-mixed (lazy-pie-plan))
    [(Ok i)
      (check-plt (& i) false)
      (let
        [report : validate.Report
          (validate.validate
            (& i.bytes)
            (&
              (validate.Policy
                (validate.Pie)
                "/lib64/ld-linux-x86-64.so.2"
                (__tl_make-array "libc.so.6")
                (validate.ExactRunpath "$ORIGIN/lib")
                false
                false)))]
        (test.assert-i64-eq report.count 0 "lazy valid"))]
    [(Err why) (test.assert-owned-string-eq why "" "lazy link")]))

;; RELRO is exact under NOW: .dynamic, .got and .got.plt lie inside the
;; PT_GNU_RELRO interval and .data and .bss start at or after its end.
(test
  dynamic-image-relro-classification
  (match (link-mixed (pie-plan))
    [(Ok i)
      (let
        [relro : i64 (relro-index (& i))]
        (test.assert-true (>= relro 0) "RELRO present")
        (when
          (>= relro 0)
          (let
            [r : image.ImageSegment (array-ref i.segments relro)]
            [lo : i64 r.address]
            [hi : i64 (+ r.address r.memory-size)]
            (test.assert-i64-eq (% hi 4096) 0 "RELRO ends on a page")
            (for [k (iterator.range 0 (array-length i.sections))]
              (let
                [s : (& i image.ImageSection) (& (array-ref i.sections k))]
                (when
                  (!= (bit-and s.flags 1) 0)
                  (if (or
                    (string.eq (& s.name) ".dynamic")
                    (string.eq (& s.name) ".got")
                    (string.eq (& s.name) ".got.plt"))
                    (test.assert-true
                      (and (>= s.address lo) (<= (+ s.address s.size) hi))
                      (string.copy (& s.name)))
                    (test.assert-true
                      (>= s.address hi)
                      (string.copy (& s.name))))))))))]
    [(Err why) (test.assert-owned-string-eq why "" "link mixed")]))

(define r-dtpoff32 : i64
  21)
(define r-tlsgd : i64
  19)
(define r-tlsld : i64
  20)
(define r-gottpoff : i64
  22)
(define r-tpoff32 : i64
  23)

;; A thread-local (STT_TLS) symbol, global or file-local.
(define (tls-symbol!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [value : i64]
  [global : bool]) : i64
  (let
    [index : i64 g.symbols.len]
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        section
        value
        global
        false
        true
        false
        (bit-or
          (if global
            16
            0)
          6)
        0
        4))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add TLS symbol")])
    index))

(define (code!
  [g : (&mut graph.Graph)]
  [section : i64]
  [at : i64]
  [bytes : (& (Slice i64))]) : unit
  (for [k (iterator.range 0 (length bytes))]
    (set!
      (array-ref (array-ref g.sections.slots section).bytes (+ at k))
      (cast (array-ref bytes k) : u8))))

(define (bytes-are?
  [data : (& (__tl_dyn-array u8))]
  [at : i64]
  [bytes : (& (Slice i64))]) : bool
  (all? [k (iterator.range 0 (length bytes))]
    (= (cast (array-ref data (+ at k)) : i64) (array-ref bytes k))))

(define (segment-of [i : (& image.DynamicImage)] [kind : i64]) : i64
  (for [k (iterator.range 0 (array-length i.segments))]
    (when
      (= (loader.segment-type (array-ref i.segments k).segment) kind)
      (return k)))
  -1)

;; The .dynsym index of `name`, or -1.
(define (symbol-index [i : (& image.DynamicImage)] [name : (& str)]) : i64
  (for [k (iterator.range 0 (array-length i.symbols))]
    (when (string.eq (& (array-ref i.symbols k).name) name) (return k)))
  -1)

;; A PIE whose `-fPIC` code reaches `tv` (.tdata) through the
;; general-dynamic, initial-exec and local-dynamic sequences and `tb` (.tbss)
;; by local-exec and DTPOFF32, with a function address in .data.rel.ro.
(define (link-tls-pie) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 64)]
    [tdata : i64 (section! (&mut g) ".tdata" input.tdata 8)]
    [tbss : i64 (section! (&mut g) ".tbss" input.tbss 32)]
    [relro : i64 (section! (&mut g) ".data.rel.ro" input.data 8)]
    [start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [tv : i64 (tls-symbol! (&mut g) "tv" tdata 4 true)]
    [tb : i64 (tls-symbol! (&mut g) "tb" tbss 8 false)]
    [get : i64 (symbol! (&mut g) "__tls_get_addr" graph.undefined 0 0)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (code! (&mut g) text 0 (& (array 102 72 141 61 0 0 0 0 102 102 72 232)))
    (code! (&mut g) text 16 (& (array 72 139 5)))
    (code! (&mut g) text 32 (& (array 72 141 61 0 0 0 0 232)))
    (edge! (&mut g) text 4 tv r-tlsgd -4)
    (edge! (&mut g) text 12 get r-plt32 -4)
    (edge! (&mut g) text 19 tv r-gottpoff -4)
    (edge! (&mut g) text 24 tb r-tpoff32 0)
    (edge! (&mut g) text 35 tv r-tlsld -4)
    (edge! (&mut g) text 40 get r-plt32 -4)
    (edge! (&mut g) text 48 tb r-dtpoff32 0)
    (edge! (&mut g) relro 0 start r-64 0)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 0)
      (& (selection (& (__tl_make-array String 0))))
      (& (pie-plan))
      "_start")))

;; #11280: the PIE relaxes every TLS sequence to local-exec against a PT_TLS
;; template that opens PT_GNU_RELRO with .data.rel.ro. The thread-pointer
;; offset of an address A is (A - start) - round_up(memsz, align): .tdata
;; holds 8 bytes at 16-byte alignment and .tbss 32 after it, so memsz is 48,
;; `tv` (.tdata + 4) is at -44 and `tb` (.tbss + 8) at -24.
(test
  dynamic-image-pie-relaxes-tls-and-protects-relro-data
  (match (link-tls-pie)
    [(Ok i)
      (let
        [text : image.ImageSection (section-of (& i) ".text")]
        [tdata : image.ImageSection (section-of (& i) ".tdata")]
        [tbss : image.ImageSection (section-of (& i) ".tbss")]
        [relro-data : image.ImageSection (section-of (& i) ".data.rel.ro")]
        [tls : i64 (segment-of (& i) 7)]
        [relro : i64 (segment-of (& i) loader.pt-gnu-relro)]
        [t : i64 text.offset]
        (test.assert-true (>= tls 0) "PT_TLS")
        (test.assert-i64-eq tdata.flags 1027 ".tdata is SHF_TLS")
        (test.assert-i64-eq tbss.kind 8 ".tbss is SHT_NOBITS")
        (test.assert-i64-eq
          (array-ref i.segments tls).address
          tdata.address
          "PT_TLS starts at .tdata")
        (test.assert-i64-eq (array-ref i.segments tls).file-size 8 "template")
        (test.assert-i64-eq
          (array-ref i.segments tls).memory-size
          48
          "template and zeroed block")
        (test.assert-i64-eq (array-ref i.segments tls).alignment 16 "align")
        (test.assert-i64-eq
          (array-ref i.segments relro).address
          tdata.address
          "RELRO opens with the TLS template")
        (test.assert-true
          (<=
            (+ relro-data.address relro-data.size)
            (+
              (array-ref i.segments relro).address
              (array-ref i.segments relro).memory-size))
          ".data.rel.ro inside RELRO")
        (test.assert-true
          (>= (symbol-relocation (& i.relocations) image.r-relative 0 true) 0)
          ".data.rel.ro takes R_X86_64_RELATIVE")
        ;; GD: mov %fs:0,%rax; lea tv@tpoff(%rax),%rax.
        (test.assert-true
          (bytes-are?
            (& i.bytes)
            t
            (& (array 100 72 139 4 37 0 0 0 0 72 141 128)))
          "general-dynamic relaxed")
        (test.assert-i64-eq (pc32-at (& i.bytes) (+ t 12)) -44 "tv@tpoff")
        ;; IE: mov $tv@tpoff,%rax.
        (test.assert-true
          (bytes-are? (& i.bytes) (+ t 16) (& (array 72 199 192)))
          "initial-exec relaxed")
        (test.assert-i64-eq (pc32-at (& i.bytes) (+ t 19)) -44 "IE tv@tpoff")
        (test.assert-i64-eq (pc32-at (& i.bytes) (+ t 24)) -24 "tb@tpoff")
        ;; LD: mov %fs:0,%rax behind data16 prefixes; DTPOFF32 is @tpoff.
        (test.assert-true
          (bytes-are?
            (& i.bytes)
            (+ t 32)
            (& (array 102 102 102 100 72 139 4 37 0 0 0 0)))
          "local-dynamic relaxed")
        (test.assert-i64-eq (pc32-at (& i.bytes) (+ t 48)) -24 "tb@dtpoff")
        (test.assert-false
          (has-section? (& i) ".plt")
          "no __tls_get_addr call remains")
        (test.assert-owned-string-eq (first-reason (& i.bytes)) "" "accepted")
        ;; PT_TLS off its alignment, and RELRO ending before .data.rel.ro.
        (let
          [misaligned : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          [uncovered : (__tl_dyn-array u8)
            (bytes-of (& i.bytes) 0 (array-length i.bytes))]
          (le.set-u64! (&mut misaligned) (+ (+ 64 (* tls 56)) 48) 4096)
          (le.set-u64! (&mut misaligned) (+ (+ 64 (* tls 56)) 16) 4)
          (le.set-u64! (&mut misaligned) (+ (+ 64 (* tls 56)) 24) 4)
          (le.set-u64! (&mut misaligned) (+ (+ 64 (* tls 56)) 8) 4)
          (le.set-u64! (&mut uncovered) (+ (+ 64 (* relro 56)) 40) 0)
          (test.assert-true
            (reports?
              (& (validate.validate (& misaligned) (& (pie-policy))))
              "PT_TLS alignment or address invalid")
            "misaligned PT_TLS rejected")
          (test.assert-true
            (reports?
              (& (validate.validate (& uncovered) (& (pie-policy))))
              ".data.rel.ro outside RELRO")
            ".data.rel.ro outside RELRO rejected")))]
    [(Err why) (test.assert-owned-string-eq why "" "link TLS PIE")]))

;; A DSO: general-dynamic access to the exported `tv`, local-dynamic access
;; to file-local `tl`, and initial-exec access to `tl`.
(define (link-tls-dso [tpoff : bool]) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 64)]
    [tdata : i64 (section! (&mut g) ".tdata" input.tdata 16)]
    [_api : i64 (symbol! (&mut g) "api" text 0 2)]
    [tv : i64 (tls-symbol! (&mut g) "tv" tdata 4 true)]
    [tl : i64 (tls-symbol! (&mut g) "tl" tdata 8 false)]
    [get : i64 (symbol! (&mut g) "__tls_get_addr" graph.undefined 0 0)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (edge! (&mut g) text 4 tv r-tlsgd -4)
    (edge! (&mut g) text 12 get r-plt32 -4)
    (edge! (&mut g) text 19 tl r-gottpoff -4)
    (edge! (&mut g) text 35 tl r-tlsld -4)
    (edge! (&mut g) text 40 get r-plt32 -4)
    (edge! (&mut g) text 48 tl r-dtpoff32 0)
    (when tpoff (edge! (&mut g) text 56 tl r-tpoff32 0))
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Dso)
          false
          true
          (bind.ExportAll)
          (__tl_make-array String 0)))
      (slice-view rows 0 0)
      (& (selection (& (__tl_make-array String 0))))
      (& (dso-plan))
      "")))

;; #11280: a DSO keeps the dynamic TLS models: a GOT pair with symbolic
;; DTPMOD64/DTPOFF64 for the preemptible `tv`, the module's DTPMOD64 pair for
;; local-dynamic access, a TPOFF64 word for initial-exec access (DT_FLAGS
;; gains DF_STATIC_TLS) and `tv`'s .dynsym value as its template offset.
(test
  dynamic-image-dso-tls-models
  (match (link-tls-dso false)
    [(Ok i)
      (let
        [got : image.ImageSection (section-of (& i) ".got")]
        [text : image.ImageSection (section-of (& i) ".text")]
        [tv : i64 (symbol-index (& i) "tv")]
        [gd : i64
          (symbol-relocation (& i.relocations) image.r-dtpmod64 tv true)]
        [off : i64
          (symbol-relocation (& i.relocations) image.r-dtpoff64 tv true)]
        [ld : i64 (symbol-relocation (& i.relocations) image.r-dtpmod64 0 true)]
        [ie : i64 (find-relocation (& i.relocations) image.r-tpoff64)]
        (test.assert-true (> tv 0) "tv exported")
        (test.assert-i64-eq
          (cast (array-ref i.symbols tv).symbol.value : i64)
          4
          "STT_TLS value is the template offset")
        (test.assert-true (and (>= gd 0) (>= off 0)) "GD pair rows")
        (test.assert-i64-eq
          (+ (array-ref i.relocations gd).offset 8)
          (array-ref i.relocations off).offset
          "GD pair is adjacent")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 4))
          (- (array-ref i.relocations gd).offset (+ text.address 8))
          "TLSGD reaches the pair")
        (test.assert-true (>= ld 0) "LD module row")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 35))
          (- (array-ref i.relocations ld).offset (+ text.address 39))
          "TLSLD reaches the module pair")
        (test.assert-i64-eq
          (pc32-at (& i.bytes) (+ text.offset 48))
          8
          "DTPOFF32 is the template offset")
        (test.assert-true (>= ie 0) "TPOFF64 row")
        (test.assert-i64-eq (array-ref i.relocations ie).symbol 0 "IE local")
        (test.assert-i64-eq (array-ref i.relocations ie).addend 8 "IE offset")
        (test.assert-true
          (and
            (>= (array-ref i.relocations ie).offset got.address)
            (< (array-ref i.relocations ie).offset (+ got.address got.size)))
          "TLS words in .got")
        (test.assert-i64-eq
          (bit-and (dynamic-value (& i) dynamic.dt-flags) 16)
          16
          "DF_STATIC_TLS"))]
    [(Err why) (test.assert-owned-string-eq why "" "link TLS DSO")])
  (match (link-tls-dso true)
    [(Ok _) (test.assert-true false "local-exec TLS in a DSO linked")]
    [(Err why)
      (test.assert-true
        (string.contains (& why) "local-exec TLS access in a shared object")
        "local-exec TLS in a DSO is rejected")]))

;; Review of #11280: a profile may turn RELRO off. A DSO with .data.rel.ro
;; then links without PT_GNU_RELRO, and the validator does not ask for one.
(test
  dynamic-image-dso-relro-data-without-relro
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [relro : i64 (section! (&mut g) ".data.rel.ro" input.data 8)]
    [api : i64 (symbol! (&mut g) "api" text 0 2)]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    [plan : loader.LoaderPlan
      (loader.LoaderPlan
        true
        (bind.Dso)
        ""
        "libdemo.so.1"
        ""
        dynamic.df-bind-now
        dynamic.df-1-now
        false
        false
        (loader.shared-segments false))]
    (edge! (&mut g) relro 0 api r-64 0)
    (graph.resolve-winners! (&mut g))
    (match (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Dso)
          false
          false
          (bind.ExportAll)
          (__tl_make-array String 0)))
      (slice-view rows 0 0)
      (& (selection (& (__tl_make-array String 0))))
      (& plan)
      "")
      [(Ok i)
        (test.assert-true (has-section? (& i) ".data.rel.ro") ".data.rel.ro")
        (test.assert-i64-eq
          (segment-of (& i) loader.pt-gnu-relro)
          -1
          "no PT_GNU_RELRO")
        (test.assert-owned-string-eq
          (validate.failure-text
            (&
              (validate.validate
                (& i.bytes)
                (&
                  (validate.Policy
                    (validate.Shared)
                    ""
                    (__tl_make-array "libc.so.6")
                    (validate.NoRunpath)
                    false
                    true)))))
          ""
          "accepted without RELRO")]
      [(Err why) (test.assert-owned-string-eq why "" "link without RELRO")])))

;; An undefined reference to `name`, `weak` or strong.
(define (boundary-ref! [g : (&mut graph.Graph)] [name : (& str)] [weak : bool]) : i64
  (let
    [index : i64 g.symbols.len]
    (match (graph.add-symbol!
      g
      (graph.LinkSymbol
        (string.copy name)
        graph.undefined
        0
        true
        weak
        false
        false
        (if weak
          32
          16)
        0
        0))
      [(Ok) unit]
      [(Err why) (test.assert-owned-string-eq why "" "add reference")])
    index))

;; Linker boundaries (#11290): the four words of .data.rel.ro, alone in its
;; output section, name `__start_mysec`, `__stop_mysec` (strong or `weak`),
;; `__init_array_start` and `__init_array_end`. With `present`, two `mysec`
;; sections sit around an `other` one and an .init_array holds one pointer.
(define (link-bounds [weak : bool] [present : bool]) : image.ImageResult
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 16)]
    [data : i64 (section! (&mut g) ".data.rel.ro" input.data 32)]
    [_start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [start : i64 (boundary-ref! (&mut g) "__start_mysec" weak)]
    [stop : i64 (boundary-ref! (&mut g) "__stop_mysec" weak)]
    [first : i64 (boundary-ref! (&mut g) "__init_array_start" false)]
    [last : i64 (boundary-ref! (&mut g) "__init_array_end" false)]
    [names : (__tl_dyn-array String) (__tl_make-array "puts" "stdout")]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (when
      present
      (let
        [a : i64 (section! (&mut g) "mysec" input.data 8)]
        [_other : i64 (section! (&mut g) "other" input.data 8)]
        [_b : i64 (section! (&mut g) "mysec" input.data 8)]
        [array : i64 (section! (&mut g) ".init_array" input.data 8)]
        (graph.add-init-array! (&mut g) array 1 -1)
        (edge! (&mut g) a 0 _start r-64 0)))
    (edge! (&mut g) data 0 start r-64 0)
    (edge! (&mut g) data 8 stop r-64 0)
    (edge! (&mut g) data 16 first r-64 0)
    (edge! (&mut g) data 24 last r-64 0)
    (graph.resolve-winners! (&mut g))
    (image.link!
      (&mut g)
      (&
        (bind.Policy
          (bind.Pie)
          false
          true
          (bind.ExportReferenced)
          (__tl_make-array String 0)))
      (slice-view rows 0 2)
      (& (selection (& names)))
      (& (pie-plan))
      "_start")))

;; The dynamic relocation of the `n`th boundary word, or -1.
(define (word-relocation [i : (& r image.DynamicImage)] [n : i64]) : i64
  (relocation-at
    (& i.relocations)
    (+ (section-of i ".data.rel.ro").address (* n 8))))

;; The R_X86_64_RELATIVE addend of the `n`th boundary word, or -1.
(define (word-target [i : (& r image.DynamicImage)] [n : i64]) : i64
  (let
    [k : i64 (word-relocation i n)]
    (if (and (>= k 0) (= (array-ref i.relocations k).kind image.r-relative))
      (array-ref i.relocations k).addend
      -1)))

;; Whether the `n`th boundary word resolves to 0: an R_X86_64_64 with addend
;; 0, or no relocation over zero bytes.
(define (word-zero? [i : (& r image.DynamicImage)] [n : i64]) : bool
  (let
    [k : i64 (word-relocation i n)]
    [at : i64 (+ (section-of i ".data.rel.ro").offset (* n 8))]
    (if (>= k 0)
      (and
        (= (array-ref i.relocations k).kind image.r-64)
        (= (array-ref i.relocations k).addend 0))
      (all? [b (iterator.range at (+ at 8))]
        (= (array-ref i.bytes b) 0)))))

(define (check-present-bounds [weak : bool]) : unit
  (match (link-bounds weak true)
    [(Ok i)
      (let
        [data : image.ImageSection (section-of (& i) ".data")]
        [start : i64 (word-target (& i) 0)]
        [stop : i64 (word-target (& i) 1)]
        [first : i64 (word-target (& i) 2)]
        [last : i64 (word-target (& i) 3)]
        (test.assert-true (> start data.address) "__start_mysec in .data")
        (test.assert-i64-eq
          (- stop start)
          24
          "the two 16-aligned mysec sections run without `other`")
        (test.assert-i64-eq (- last first) 8 "one init_array pointer")
        (test.assert-i64-eq
          (dynamic-value (& i) dynamic.dt-init-array)
          first
          "__init_array_start is DT_INIT_ARRAY")
        (for [k (iterator.range 0 (array-length i.symbols))]
          (test.assert-false
            (string.contains (& (array-ref i.symbols k).name) "mysec")
            "boundaries are not exported"))
        (test.assert-owned-string-eq
          (first-reason (& i.bytes))
          ""
          "validator accepts"))]
    [(Err why) (test.assert-owned-string-eq why "" "present bounds")]))

(test
  dynamic-image-linker-boundaries
  (check-present-bounds false)
  (check-present-bounds true)
  ;; Without `mysec` a weak reference stays 0, as GNU ld leaves it, and a
  ;; strong one fails; the empty arrays' boundaries are equal.
  (match (link-bounds true false)
    [(Ok i)
      (test.assert-true (> (word-target (& i) 2) 0) "__init_array_start")
      (test.assert-i64-eq
        (word-target (& i) 2)
        (word-target (& i) 3)
        "empty init_array")
      (for [n (iterator.range 0 2)]
        (test.assert-i64-eq (word-target (& i) n) -1 "no RELATIVE for mysec")
        (test.assert-true (word-zero? (& i) n) "a weak absent bound is 0"))]
    [(Err why) (test.assert-owned-string-eq why "" "weak absent")])
  (match (link-bounds false false)
    [(Ok _) (test.assert-true false "a strong absent __start_mysec linked")]
    [(Err why)
      (test.assert-true
        (and
          (string.contains (& why) "mysec")
          (string.contains (& why) "undefined symbol"))
        why)]))