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
(import stdlib.byte_le as le)
(import stdlib.vector)
(import (vector.vector select.NeededProvider core) as needed_vec)
(import (vector.vector select.NeededVersion core) as version_vec)
(import (vector.vector select.Binding core) as binding_vec)
(import (vector.vector select.Diagnostic core) as diagnostic_vec)
(import (vector.vector String) as strings)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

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
    (select.DsoSelection needed bindings (strings.new) (diagnostic_vec.new))))

(define (providers) : (__tl_dyn-array bind.Provider)
  (__tl_make-array
    (bind.Provider "puts" 0 true bind.provider-function 0 false false 1 12 64)
    (bind.Provider "stdout" 0 true bind.provider-object 8 false false 2 20 128)))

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
        (bind.Provider "small" 0 true bind.provider-object 8 false false 1 20 8)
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
          4352))]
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

;; An input `.sframe` table fails closed: the image has no .sframe or
;; PT_GNU_SFRAME to carry it, and dropping it would lose unwind metadata.
(test
  dynamic-image-rejects-sframe-input
  (let
    [g : graph.Graph (graph.new)]
    [text : i64 (section! (&mut g) ".text" input.code 32)]
    [_frames : i64 (section! (&mut g) ".sframe" input.sframe 64)]
    [_start : i64 (symbol! (&mut g) "_start" text 0 2)]
    [names : (__tl_dyn-array String) (__tl_make-array "puts" "stdout")]
    [rows : (__tl_dyn-array bind.Provider) (providers)]
    (graph.resolve-winners! (&mut g))
    (match (image.link!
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
      "_start")
      [(Ok _) (test.assert-true false "an .sframe input linked")]
      [(Err why)
        (test.assert-true
          (string.contains
            (& why)
            "dynamic image: .sframe: SFrame is not written into a dynamic image")
          why)])))