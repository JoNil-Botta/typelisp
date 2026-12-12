;; The loadable image of a PIE or DSO output (#8298): #8292's binding plan,
;; #8293's DSO selection and the loader plan become PT_INTERP, PT_DYNAMIC,
;; .dynsym/.dynstr/.gnu.hash, .gnu.version/.gnu.version_r, .rela.dyn and
;; .rela.plt, the GOT and a lazy-capable PLT, placed under the loader plan's
;; program headers with PT_GNU_RELRO over .dynamic and the GOT.
;;
;; Every table is encoded by the shared codecs (`linker_elf_dynamic`,
;; `linker_elf_version_codec`), and input sections are placed through the
;; static planner's class placement. The emission decisions are returned as
;; typed data (`DynamicImage`) beside the bytes so an independent image
;; validator can compare them. Only outputs the loader plan made dynamic reach
;; this writer: a TypeLisp-only link has a static loader plan and never gets
;; PT_INTERP or DT_NEEDED.
;;
;; Addresses equal file offsets from 0. The static writer's merged .eh_frame
;; with its .eh_frame_hdr search table (PT_GNU_EH_FRAME) and merged .sframe
;; (PT_GNU_SFRAME) follow .rodata; the TLS template (.tdata, .tbss; PT_TLS)
;; and .data.rel.ro open the writable segment inside PT_GNU_RELRO. Inputs with
;; TypeLisp's static tables are rejected, never dropped.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import linker_elf_static_unwind as unwind)
(import linker_elf_static_sframe as sframe)
(import linker_elf_static_backtrace as backtrace)
(import linker_elf_static_dwarf as dwarf)
(import linker_elf_static_dwarf_profile as dwarf_profile)
(import linker_elf_dynamic_bind as bind)
(import linker_elf_dynamic_image_got as relaxation)
(import linker_elf_dynamic_loader as loader)
(import linker_elf_dynamic as dynamic)
(import linker_elf_version_codec as versions)
(import linker_elf_dso_select as select)
(import linker_elf_image_validate as validate)
(import linker_elf_object_reader as elf)
(import compiler_object_elf as object_elf)
(import compiler_object_layout as obj)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.vector)
(import (vector.vector i64) as i64_vec)
(import (vector.vector versions.VersionAux core) as aux_vec)
(import (vector.vector versions.VersionRecord core) as record_vec)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(define page : i64
  4096)

;; Output sections in file order.
(define interp : i64
  0)
(define gnu-hash : i64
  1)
(define dynsym : i64
  2)
(define dynstr : i64
  3)
(define versym : i64
  4)
(define verneed : i64
  5)
(define rela-dyn : i64
  6)
(define rela-plt : i64
  7)
(define plt : i64
  8)
(define text : i64
  9)
(define rodata : i64
  10)
(define eh-frame-hdr : i64
  11)
(define eh-frame : i64
  12)
(define sframe-table : i64
  13)
(define tdata : i64
  14)
(define tbss : i64
  15)
(define relro-data : i64
  16)
(define dynamic-section : i64
  17)
(define got : i64
  18)
(define got-plt : i64
  19)
(define data : i64
  20)
(define bss : i64
  21)
(define section-kinds : i64
  22)

;; Relocation types.
(define r-64 : i64
  1)
(define r-copy : i64
  5)
(define r-glob-dat : i64
  6)
(define r-jump-slot : i64
  7)
(define r-relative : i64
  8)
(define r-dtpmod64 : i64
  16)
(define r-dtpoff64 : i64
  17)
(define r-tpoff64 : i64
  18)

(define (section-name [kind : i64]) : String
  (match kind
    [0 ".interp"]
    [1 ".gnu.hash"]
    [2 ".dynsym"]
    [3 ".dynstr"]
    [4 ".gnu.version"]
    [5 ".gnu.version_r"]
    [6 ".rela.dyn"]
    [7 ".rela.plt"]
    [8 ".plt"]
    [9 ".text"]
    [10 ".rodata"]
    [11 ".eh_frame_hdr"]
    [12 ".eh_frame"]
    [13 ".sframe"]
    [14 ".tdata"]
    [15 ".tbss"]
    [16 ".data.rel.ro"]
    [17 ".dynamic"]
    [18 ".got"]
    [19 ".got.plt"]
    [20 ".data"]
    [_ ".bss"]))

(define (section-type [kind : i64]) : i64
  (match kind
    [1 1879048182]
    [2 11]
    [3 3]
    [4 1879048191]
    [5 1879048190]
    [6 4]
    [7 4]
    [13 1879048180]
    [15 8]
    [17 6]
    [21 8]
    [_ 1]))

;; SHF_WRITE 1, SHF_ALLOC 2, SHF_EXECINSTR 4, SHF_INFO_LINK 64, SHF_TLS 1024.
(define (section-flags [kind : i64]) : i64
  (cond
    [(= kind rela-plt) 66]
    [(or (= kind plt) (= kind text)) 6]
    [(or (= kind tdata) (= kind tbss)) 1027]
    [(>= kind relro-data) 3]
    [else 2]))

(define (entry-size [kind : i64]) : i64
  (match kind
    [2 24]
    [4 2]
    [6 24]
    [7 24]
    [8 16]
    [17 16]
    [18 8]
    [19 8]
    [_ 0]))

(defstruct ImageSection
  (name String)
  (kind i64)
  (flags i64)
  (address i64)
  (offset i64)
  (size i64)
  (link i64)
  (info i64)
  (alignment i64)
  (entry-size i64))

;; `segment` is `(p_type << 3) | p_flags`, as in `loader.LoaderPlan`.
(defstruct ImageSegment
  (segment i64)
  (offset i64)
  (address i64)
  (file-size i64)
  (memory-size i64)
  (alignment i64))

;; One Elf64_Rela row; `symbol` is the .dynsym index.
(defstruct DynamicRelocation
  (offset i64)
  (kind i64)
  (symbol i64)
  (addend i64))

;; One .dynsym row by name, with its version index (.gnu.version).
(defstruct ImageSymbol
  (name String)
  (symbol dynamic.DynamicSymbol)
  (version i64))

;; What the writer decided, beside the bytes it wrote.
(defstruct DynamicImage
  (output bind.Output)
  (entry i64)
  (interpreter String)
  (needed (__tl_dyn-array String))
  (sections (__tl_dyn-array ImageSection))
  (segments (__tl_dyn-array ImageSegment))
  (dynamic (__tl_dyn-array dynamic.DynamicEntry))
  (symbols (__tl_dyn-array ImageSymbol))
  (relocations (__tl_dyn-array DynamicRelocation))
  (plt-relocations (__tl_dyn-array DynamicRelocation))
  (bytes (__tl_dyn-array u8)))

(defenum ImageResult
  (Ok DynamicImage)
  (Err String))

(define (fail [why : String]) : ImageResult
  (Err (cat.str-cat "dynamic image: " why)))

(define (align [n : i64] [a : i64]) : i64
  (layout.align n a))

;; Per canonical symbol: its .dynsym row before hashing, GOT slot, PLT slot
;; and copy offset, each -1 when absent.
(defstruct Slots
  (canonical (__tl_dyn-array i64))
  (row (__tl_dyn-array i64))
  (got (__tl_dyn-array i64))
  (plt (__tl_dyn-array i64))
  (copy (__tl_dyn-array i64))
  (got-symbols i64_vec.Vec)
  (plt-symbols i64_vec.Vec)
  (copy-size i64)
  ;; The copy space's alignment: the largest copied symbol's.
  (copy-align i64)
  (relative i64)
  (symbolic i64)
  ;; TLS GOT words after the ordinary slots: per symbol the initial-exec
  ;; word and the general-dynamic pair (-1 when absent), the module's
  ;; local-dynamic pair (-1 when absent), the word count and their
  ;; DTPMOD64/DTPOFF64/TPOFF64 rows.
  (tls-ie (__tl_dyn-array i64))
  (tls-gd (__tl_dyn-array i64))
  (tls-ld i64)
  (tls-words i64)
  (tls-relocs i64))

(define (got-kind? [kind : i64]) : bool
  (or (= kind 9) (= kind 41) (= kind 42)))

(define (patched-class? [class : i64]) : bool
  (or
    (= class input.code)
    (= class input.rodata)
    (= class input.abort-rows)
    (= class input.data)
    (= class input.tdata)))

;; Classes whose bytes the image copies: the patched ones and the merged
;; unwind and SFrame tables, which their planners already relocated.
(define (copied-class? [class : i64]) : bool
  (or
    (patched-class? class)
    (= class input.unwind)
    (= class input.unwind-index)
    (= class input.sframe)
    (= class input.backtrace-map)
    (= class input.backtrace-strings)))

(define (filled [n : i64] [value : i64]) : (__tl_dyn-array i64)
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    (for [i (iterator.range 0 n)]
      (set! (array-ref out i) value))
    out))

;; Whether a GOT slot for `target` takes an R_X86_64_RELATIVE: a local
;; definition, a linker boundary among them. A .dynsym symbol takes GLOB_DAT;
;; an absolute symbol holds its value and an undefined one (a weak reference
;; bound to zero) holds 0, both without a relocation.
(define (got-relative?
  [g : (& r graph.Graph)]
  [p : (& r bind.Plan)]
  [target : i64]) : bool
  (let
    [section : i64 (array-ref g.symbols.slots target).section]
    (and
      (bind.position-independent? (& p.output))
      (not (bind.dynsym? p target))
      (or (>= section 0) (> (layout.boundary-class section) 0)))))

;; A copied symbol's alignment, as GNU ld takes it: the lowest set bit of the
;; provider's st_value, at least 8 and at most a page.
(define (copy-alignment [value : i64]) : i64
  (let
    [low : i64 (bit-and value (- 0 value))]
    (cond [(or (<= low 0) (>= low page)) page] [(< low 8) 8] [else low])))

;; GOT and PLT slots, copy space and dynamic relocation counts from the
;; plan's edge forms. A GOT access the plan binds locally and whose
;; instruction relaxes (`relaxation.edge-relaxation`) takes no slot; any other keeps
;; one, which takes an R_X86_64_RELATIVE when its symbol is local.
(define (plan-slots
  [g : (& r graph.Graph)]
  [p : (& r bind.Plan)]
  [providers : (& r (Slice bind.Provider))]) : Slots
  (let
    [n : i64 g.symbols.len]
    [s : Slots
      (Slots
        (bind.canonical-symbols g)
        (filled n -1)
        (filled n -1)
        (filled n -1)
        (filled n -1)
        (i64_vec.new)
        (i64_vec.new)
        0
        16
        0
        0
        (filled n -1)
        (filled n -1)
        -1
        0
        0)]
    (for [i (iterator.range 0 (array-length p.dynsym))]
      (set! (array-ref s.row (array-ref p.dynsym i)) (+ i 1)))
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [section : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (and (graph.section-live? g section) (patched-class? section.class))
          (let
            [e : i64 section.first-edge]
            (while (>= e 0)
              (let
                [edge : (& r graph.LinkEdge) (& (array-ref g.edges.slots e))]
                [target : i64 (array-ref s.canonical edge.symbol)]
                [form : i64 (bind.edge-form p e)]
                (cond
                  [(= form bind.form-none) unit]
                  [(= form bind.form-tls-ie)
                    (when
                      (< (array-ref s.tls-ie target) 0)
                      (set! (array-ref s.tls-ie target) s.tls-words)
                      (+= s.tls-words 1)
                      (+= s.tls-relocs 1))]
                  [(= form bind.form-tls-gd)
                    (when
                      (< (array-ref s.tls-gd target) 0)
                      (set! (array-ref s.tls-gd target) s.tls-words)
                      (+= s.tls-words 2)
                      (+=
                        s.tls-relocs
                        (if (bind.dynsym? p target)
                          2
                          1)))]
                  [(= form bind.form-tls-ld)
                    (when
                      (< s.tls-ld 0)
                      (set! s.tls-ld s.tls-words)
                      (+= s.tls-words 2)
                      (+= s.tls-relocs 1))]
                  [(got-kind? edge.kind)
                    (when
                      (and
                        (< (array-ref s.got target) 0)
                        (=
                          (relaxation.edge-relaxation g p section e)
                          relaxation.relax-none))
                      (set! (array-ref s.got target) s.got-symbols.len)
                      (i64_vec.push-ref! (&mut s.got-symbols) target)
                      (when (got-relative? g p target) (+= s.relative 1)))]
                  [(= form bind.form-plt)
                    (when
                      (< (array-ref s.plt target) 0)
                      (set! (array-ref s.plt target) s.plt-symbols.len)
                      (i64_vec.push-ref! (&mut s.plt-symbols) target))]
                  [(= form bind.form-relative) (+= s.relative 1)]
                  [(= form bind.form-symbolic) (+= s.symbolic 1)]
                  [else unit])
                (set! e edge.next)))))))
    (for [i (iterator.range 0 (array-length p.dynsym))]
      (let
        [symbol : i64 (array-ref p.dynsym i)]
        (when
          (bind.copied? p symbol)
          (let
            [provider : (& r bind.Provider)
              (& (array-ref providers (bind.provider-of p symbol)))]
            [size : i64 provider.size]
            [a : i64 (copy-alignment provider.value)]
            (when (> a s.copy-align) (set! s.copy-align a))
            (set! s.copy-size (align s.copy-size a))
            (set! (array-ref s.copy symbol) s.copy-size)
            ;; Each copy is bounded by the image limit, and the space saturates
            ;; just past it, so placement fails closed without overflow.
            (if (or (< size 0) (> size layout.max-image))
              (set! s.copy-size (+ layout.max-image 1))
              (+= s.copy-size size))
            (when
              (> s.copy-size layout.max-image)
              (set! s.copy-size (+ layout.max-image 1)))))))
    ;; GLOB_DAT rows for dynamic GOT slots.
    (for [i (iterator.range 0 s.got-symbols.len)]
      (when
        (bind.dynsym? p (array-ref s.got-symbols.slots i))
        (+= s.symbolic 1)))
    s))

;; The copy relocations: each copied symbol the R_X86_64_COPY names, then
;; each relocated alias.
(define (copy-relocations [p : (& r bind.Plan)]) : i64
  (let
    [count : i64 0]
    (for [i (iterator.range 0 (array-length p.dynsym))]
      (let
        [symbol : i64 (array-ref p.dynsym i)]
        (when
          (and (bind.copied? p symbol) (bind.copy-names-symbol? p symbol))
          (+= count 1))))
    (for [i (iterator.range 0 p.aliases.len)]
      (when (array-ref p.aliases.slots i).relocated (+= count 1)))
    count))

;; One dynsym row's name and kind before addresses are known.
(defstruct Row
  (name String)
  ;; Graph symbol, or -1 for an alias of a copy.
  (symbol i64)
  ;; The copied symbol an alias shares, else -1.
  (copy-of i64)
  (defined bool)
  ;; Bound to a DSO definition: an import or a copy, which takes the
  ;; definition's version.
  (bound bool)
  (info i64)
  (other i64)
  (size i64)
  (version i64)
  ;; For an alias of a copy, its provider row, whose definition's version it
  ;; takes as GNU ld and ld.lld do; else -1.
  (provider i64))

;; A row's .dynstr name: a reference written `name@V` is bound to the DSO's
;; `name` at version V, which .gnu.version_r carries, so only `name` is
;; written.
(define (dynamic-name [row : (& r Row)]) : String
  (let
    [at : i64 (string.index-of-byte (& row.name) 0 (cast 64 : u8))]
    (if (and row.bound (>= at 0))
      (string.substring (& row.name) 0 at)
      (string.copy (& row.name)))))

(define (provider-type [kind : i64]) : i64
  (cond
    [(= kind bind.provider-function) 2]
    [(= kind bind.provider-object) 1]
    [(= kind bind.provider-tls) 6]
    [else 0]))

(define (symbol-defined? [s : (& r graph.LinkSymbol)]) : bool
  (or (>= s.section 0) (= s.section graph.absolute)))

;; Whether .gnu.hash covers `row`: a definition, or an import whose canonical
;; PLT entry gives it an address (glibc finds that only through the hash).
(define (hashed? [p : (& r bind.Plan)] [row : (& Row)]) : bool
  (or row.defined (and (>= row.symbol 0) (bind.canonical-plt? p row.symbol))))

(define (rows-of
  [g : (& r graph.Graph)]
  [p : (& r bind.Plan)]
  [providers : (& r (Slice bind.Provider))]) : (__tl_dyn-array Row)
  (let
    [n : i64 (array-length p.dynsym)]
    [out : (__tl_dyn-array Row) (__tl_make-array Row (+ (+ n p.aliases.len) 1))]
    (set! (array-ref out 0) (Row "" -1 -1 false false 0 0 0 0 -1))
    (for [i (iterator.range 0 n)]
      (let
        [symbol : i64 (array-ref p.dynsym i)]
        [s : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
        [provider : i64 (bind.provider-of p symbol)]
        [copied : bool (bind.copied? p symbol)]
        [defined : bool (or copied (symbol-defined? s))]
        [bind-bits : i64
          (if (or
            (and copied (array-ref providers provider).weak)
            (and (not copied) s.weak))
            32
            16)]
        [type : i64
          (cond
            [copied 1]
            [defined (bit-and s.info 15)]
            [(>= provider 0)
              (provider-type (array-ref providers provider).kind)]
            [else (bit-and s.info 15)])]
        (set!
          (array-ref out (+ i 1))
          (Row
            (string.copy (& s.name))
            symbol
            -1
            defined
            (or copied (not defined))
            (bit-or bind-bits type)
            (if defined
              (bit-and s.other 3)
              0)
            (cond
              [copied (array-ref providers provider).size]
              [defined s.size]
              [else 0])
            1
            -1))))
    (for [i (iterator.range 0 p.aliases.len)]
      (let
        [a : (& r bind.CopyAlias) (& (array-ref p.aliases.slots i))]
        [q : (& r bind.Provider) (& (array-ref providers a.provider))]
        (set!
          (array-ref out (+ (+ n i) 1))
          (Row
            (string.copy (& q.name))
            -1
            a.symbol
            true
            false
            (bit-or
              (if q.weak
                32
                16)
              1)
            0
            q.size
            1
            a.provider))))
    out))

;; Version requirements: each undefined row bound to a versioned DSO
;; definition gets that version's .gnu.version_r index, numbered from 2 by
;; DT_NEEDED order and then the selection's version rows. `names` receives the
;; version names after the rows' names.
(defstruct Needs
  ;; Per needed provider and version row: the assigned index, or 0.
  (index (__tl_dyn-array (__tl_dyn-array i64)))
  (count i64))

(define (binding-of [selection : (& r select.DsoSelection)]) : names.Map
  (let
    [out : names.Map (names.with-capacity 64)]
    (for [i (iterator.range 0 selection.bindings.len)]
      (let
        [b : (& r select.Binding) (& (array-ref selection.bindings.slots i))]
        (unless
          (names.contains-borrowed? (& out) (& b.reference))
          (names.insert-ref! (&mut out) (string.copy (& b.reference)) i))))
    out))

;; The (needed provider, version row) key of row `i`'s binding, or of an
;; alias's definition version; -1 when unversioned, or `unrecorded-version`
;; for an alias whose definition version selection recorded no row for.
(define unrecorded-version : i64
  -2)

(define (version-key
  [rows : (& r (__tl_dyn-array Row))]
  [i : i64]
  [by-name : (& names.Map)]
  [selection : (& r select.DsoSelection)]
  [providers : (& r (Slice bind.Provider))]) : i64
  (when
    (>= (array-ref rows i).provider 0)
    (let
      [q : (& r bind.Provider)
        (& (array-ref providers (array-ref rows i).provider))]
      [needed : (& r select.NeededProvider)
        (& (array-ref selection.needed.slots q.dso))]
      (for [v (iterator.range 0 needed.versions.len)]
        (when
          (string.eq (& (array-ref needed.versions.slots v).name) (& q.version))
          (return (bit-or (shl q.dso 32) v))))
      (return
        (if (string.eq (& q.version) "")
          -1
          unrecorded-version))))
  (unless (array-ref rows i).bound (return -1))
  (let
    [at : i64
      (names.lookup-value-or
        (names.get-borrowed by-name (& (array-ref rows i).name))
        -1)]
    (when (< at 0) (return -1))
    (match (array-ref selection.bindings.slots at).target
      [(select.BoundDso needed _ version)
        (if (>= version 0)
          (bit-or (shl needed 32) version)
          -1)]
      [_ -1])))

(defenum NeedsResult
  (Ok Needs)
  (Err String))

;; An alias of a copy takes its definition's version, which must be one
;; selection recorded for the provider: an unrecorded version fails rather
;; than leaving the alias unversioned.
(define (plan-needs!
  [rows : (&mut r (__tl_dyn-array Row))]
  [selection : (& r select.DsoSelection)]
  [providers : (& r (Slice bind.Provider))]) : NeedsResult
  (let
    [by-name : names.Map (binding-of selection)]
    [index : (__tl_dyn-array (__tl_dyn-array i64))
      (__tl_make-array (__tl_dyn-array i64) selection.needed.len)]
    [count : i64 0]
    (for [k (iterator.range 0 selection.needed.len)]
      (set!
        (array-ref index k)
        (__tl_make-array i64 (array-ref selection.needed.slots k).versions.len)))
    (for [i (iterator.range 1 (array-length rows))]
      (let
        [key : i64 (version-key rows i (& by-name) selection providers)]
        (when
          (= key unrecorded-version)
          (let
            [q : (& r bind.Provider)
              (& (array-ref providers (array-ref rows i).provider))]
            (return
              (Err
                (cat.str-cat
                  "copy alias `"
                  (string.copy (& q.name))
                  "` is defined at version "
                  (string.copy (& q.version))
                  " of "
                  (string.copy
                    (& (array-ref selection.needed.slots q.dso).name))
                  ", which selection did not record")))))
        (when
          (>= key 0)
          (set!
            (array-ref (array-ref index (shr key 32)) (bit-and key 4294967295))
            1))))
    (for [k (iterator.range 0 (array-length index))]
      (for [v (iterator.range 0 (array-length (array-ref index k)))]
        (when
          (> (array-ref (array-ref index k) v) 0)
          (set! (array-ref (array-ref index k) v) (+ count 2))
          (+= count 1))))
    (for [i (iterator.range 1 (array-length rows))]
      (let
        [key : i64 (version-key rows i (& by-name) selection providers)]
        (when
          (>= key 0)
          (set!
            (array-ref rows i).version
            (array-ref (array-ref index (shr key 32)) (bit-and key 4294967295))))))
    (Ok (Needs index count))))

;; .gnu.version_r: one Verneed per needed provider with a used version, its
;; Vernaux rows in index order. `file` and `name` are .dynstr offsets.
(define (version-needs
  [needs : (& r Needs)]
  [files : (& r (__tl_dyn-array i64))]
  [version-names : (& r (__tl_dyn-array i64))]) : versions.VersionSection
  (let
    [records : record_vec.Vec (record_vec.new)]
    [at : i64 0]
    (for [k (iterator.range 0 (array-length needs.index))]
      (let
        [aux : aux_vec.Vec (aux_vec.new)]
        [row : (& r (__tl_dyn-array i64)) (& (array-ref needs.index k))]
        (for [v (iterator.range 0 (array-length row))]
          (let
            [index : i64 (array-ref row v)]
            (when
              (> index 0)
              (aux_vec.push-ref!
                (&mut aux)
                (versions.VersionAux
                  (+ (+ at 16) (* aux.len 16))
                  (array-ref version-names (- index 2))
                  0
                  index)))))
        (when
          (> aux.len 0)
          (let
            [size : i64 (+ 16 (* aux.len 16))]
            (record_vec.push-ref!
              (&mut records)
              (versions.VersionRecord at 0 0 (array-ref files k) aux))
            (+= at size)))))
    (versions.VersionSection (__tl_make-array u8 at) records)))

;; Section ranges in file order: `start` and `end` are offsets, `alignment`
;; the section alignment, and for .bss `end` is its memory end. Every layout
;; value (ranges, section offsets, slots, relocation rows until they are
;; written) is a file offset; `base` is the address offset 0 maps to: 0 in a
;; PIE or DSO, GNU ld's fixed image base in an ET_EXEC. `vaddr` is the one
;; mapping, applied where an absolute address is written: program and section
;; headers, e_entry, .dynsym values, address-valued .dynamic tags, the
;; r_offset and RELATIVE addend of each relocation row, GOT and .got.plt words
;; and absolute relocation fields. PC-relative, GOT-relative and TLS fields
;; are differences of two layout values, so `base` cancels out of them.
(defstruct Layout
  (base i64)
  (ranges (Array layout.Range 22))
  (headers i64)
  ;; The writable segment's first byte, where PT_GNU_RELRO starts.
  (writable-start i64)
  (relro-end i64)
  (file-end i64)
  (copy-start i64)
  (arrays (Array layout.Range 3))
  ;; The TLS template (PT_TLS): .tdata's start to .tbss's memory end, aligned
  ;; to the larger alignment of the two.
  (tls layout.Range)
  ;; TypeLisp's runtime tables, inside the .rodata range, by `table-classes`:
  ;; the backtrace map and strings, then the abort rows.
  (tables (Array layout.Range 3)))

(define (table!
  [l : (&mut Layout)]
  [kind : i64]
  [cursor : i64]
  [size : i64]
  [a : i64]) : i64
  (let
    [start : i64
      (if (> size 0)
        (align cursor a)
        cursor)]
    (set! (array-ref l.ranges kind) (layout.Range start (+ start size) a))
    (+ start size)))

(define (class-alignment [g : (& r graph.Graph)] [class : i64]) : i64
  (let
    [a : i64 1]
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [s : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
        (when
          (and (= s.class class) (graph.section-live? g s) (> s.alignment a))
          (set! a s.alignment))))
    a))

(defenum LayoutResult
  (Ok Layout)
  (Err String))

(define (class!
  [g : (&mut r graph.Graph)]
  [l : (&mut Layout)]
  [kind : i64]
  [class : i64]
  [cursor : i64]) : layout.Placement
  (let
    [a : i64 (class-alignment g class)]
    [start : i64 (align cursor a)]
    (match (layout.place-class! g class start)
      [(Ok end)
        (set! (array-ref l.ranges kind) (layout.Range start end a))
        (Ok end)]
      [(Err why) (Err why)])))

;; Read-only tables after the program headers, then text, the read-only
;; segment (.rodata, .eh_frame_hdr, .eh_frame, .sframe) and the writable
;; segment. PT_GNU_RELRO covers the writable segment's head, ending on a page
;; with RELRO: the TLS template (.tdata, then .tbss, which takes no load
;; space), .data.rel.ro, .dynamic, .got and .got.plt. .data follows with the
;; constructor arrays first, then .bss with the copy space last.
(define (place!
  [g : (&mut r graph.Graph)]
  [base : i64]
  [sizes : (& (Array i64 22))]
  [headers : i64]
  [relro : bool]
  [copy-size : i64]
  [copy-align : i64]) : LayoutResult
  (let
    [l : Layout
      (Layout
        base
        (make-array layout.Range 22)
        headers
        0
        0
        0
        0
        (make-array layout.Range 3)
        (layout.Range 0 0 0)
        (make-array layout.Range 3))]
    [aligns : (Array i64 22)
      (array 1 8 8 1 2 8 8 8 16 1 1 4 8 8 1 1 8 8 8 8 1 1)]
    [cursor : i64 (+ 64 (* 56 headers))]
    (for [kind (iterator.range 0 (+ rela-plt 1))]
      (set!
        cursor
        (table!
          (&mut l)
          kind
          cursor
          (array-ref sizes kind)
          (array-ref aligns kind))))
    (set!
      cursor
      (table! (&mut l) plt (align cursor page) (array-ref sizes plt) 16))
    (let
      [a : i64 (class-alignment g input.code)]
      [start : i64 (align cursor a)]
      (match (layout.place-text! g start)
        [(Ok end)
          (set! (array-ref l.ranges text) (layout.Range start end a))
          (set! cursor end)]
        [(Err why) (return (Err why))]))
    (set! cursor (align cursor page))
    (for [k (iterator.range 0 4)]
      (when
        (= k 1)
        (for [t (iterator.range 0 3)]
          (let
            [class : i64 (array-ref table-classes t)]
            [a : i64 (class-alignment g class)]
            [start : i64 (align cursor a)]
            (match (layout.place-class! g class start)
              [(Ok end)
                (set! (array-ref l.tables t) (layout.Range start end a))
                (set!
                  (array-ref l.ranges rodata)
                  (layout.Range
                    (if (> (range-size (& l) rodata) 0)
                      (array-ref l.ranges rodata).start
                      start)
                    end
                    (max-i64 (array-ref l.ranges rodata).alignment a)))
                (set! cursor end)]
              [(Err why) (return (Err why))]))))
      (set!
        cursor
        (match (class!
          g
          (&mut l)
          (array-ref (array rodata eh-frame-hdr eh-frame sframe-table) k)
          (array-ref
            (array input.rodata input.unwind-index input.unwind input.sframe)
            k)
          cursor)
          [(Ok end) end]
          [(Err why) (return (Err why))])))
    (set! cursor (align cursor page))
    (set! l.writable-start cursor)
    (let
      [tls-align : i64
        (max-i64 (class-alignment g input.tdata) (class-alignment g input.tbss))]
      (set!
        cursor
        (match (class! g (&mut l) tdata input.tdata (align cursor tls-align))
          [(Ok end) end]
          [(Err why) (return (Err why))]))
      (let
        [tls-end : i64
          (match (class! g (&mut l) tbss input.tbss cursor)
            [(Ok end) end]
            [(Err why) (return (Err why))])]
        (set!
          l.tls
          (layout.Range (array-ref l.ranges tdata).start tls-end tls-align))))
    (let
      [placed : (__tl_dyn-array bool) (__tl_make-array bool g.sections.len)]
      [a : i64 1]
      (for [i (iterator.range 0 g.sections.len)]
        (let
          [sec : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
          (when
            (and (graph.section-live? g sec) (relro-data? sec))
            (set! (array-ref placed i) true)
            (when (> sec.alignment a) (set! a sec.alignment)))))
      (let
        [start : i64 (align cursor a)]
        (set! cursor start)
        (for [i (iterator.range 0 g.sections.len)]
          (when
            (array-ref placed i)
            (set!
              cursor
              (match (layout.place! g i cursor)
                [(Ok end) end]
                [(Err why) (return (Err why))]))))
        (set! (array-ref l.ranges relro-data) (layout.Range start cursor a)))
      (for [kind (iterator.range dynamic-section (+ got-plt 1))]
        (set!
          cursor
          (table!
            (&mut l)
            kind
            cursor
            (array-ref sizes kind)
            (array-ref aligns kind))))
      (set!
        l.relro-end
        (if relro
          (align cursor page)
          cursor))
      (let
        [p : layout.Plan
          (layout.Plan
            (make-array layout.Range 12)
            (make-array layout.Range 3)
            0
            0
            (__tl_make-array layout.DebugSection 0))]
        [a : i64 (class-alignment g input.data)]
        [start : i64 (align l.relro-end a)]
        ;; `.data` as `layout.place-data!` places it, less .data.rel.ro.
        [end : i64
          (match (layout.place-arrays! g (&mut p) (&mut placed) start)
            [(Ok arrays-end)
              (match (layout.place-sections! g input.data (& placed) arrays-end)
                [(Ok end) end]
                [(Err why) (return (Err why))])]
            [(Err why) (return (Err why))])]
        (set! (array-ref l.ranges data) (layout.Range start end a))
        (set! l.arrays p.arrays)
        (set! l.file-end end)
        (set!
          cursor
          (match (class! g (&mut l) bss input.bss end)
            [(Ok end) end]
            [(Err why) (return (Err why))]))
        (set! l.copy-start (align cursor copy-align))
        (when
          (> copy-size 0)
          (set!
            (array-ref l.ranges bss)
            (layout.Range
              (array-ref l.ranges bss).start
              (+ l.copy-start copy-size)
              (if (< (array-ref l.ranges bss).alignment copy-align)
                copy-align
                (array-ref l.ranges bss).alignment))))
        (when
          (> (array-ref l.ranges bss).end layout.max-image)
          (return (Err "dynamic image exceeds layout limit")))
        (Ok l)))))

(define (max-i64 [a : i64] [b : i64]) : i64
  (if (> a b)
    a
    b))

;; TypeLisp's runtime tables, placed at the end of the read-only data.
(define table-classes : (Array i64 3)
  (array input.backtrace-map input.backtrace-strings input.abort-rows))

;; 1 + the `table-classes` index of a table boundary's class, or 0.
(define (table-of [section : i64]) : i64
  (let
    [class : i64 (layout.boundary-class section)]
    (cond
      [(= class input.backtrace-map) 1]
      [(= class input.backtrace-strings) 2]
      [(= class input.abort-rows) 3]
      [else 0])))

;; The output section that holds an input section.
(define (output-kind [section : (& graph.LinkSection)]) : i64
  (let
    [class : i64 section.class]
    (cond
      [(= class input.code) text]
      [(or
          (= class input.rodata)
          (= class input.abort-rows)
          (= class input.backtrace-map)
          (= class input.backtrace-strings))
        rodata]
      [(relro-data? section) relro-data]
      [(= class input.data) data]
      [(= class input.tdata) tdata]
      [(= class input.tbss) tbss]
      [(= class input.unwind) eh-frame]
      [(= class input.unwind-index) eh-frame-hdr]
      [(= class input.sframe) sframe-table]
      [else bss])))

;; Whether live TLS sections hold any bytes: a PT_TLS template.
(define (tls-template? [g : (& r graph.Graph)]) : bool
  (any? [i (iterator.range 0 g.sections.len)]
    (let
      [sec : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
      (and
        (or (= sec.class input.tdata) (= sec.class input.tbss))
        (> sec.size 0)
        (graph.section-live? g sec)))))

;; GNU ld's `.data.rel.ro` and `.data.rel.ro.*` (with `.data.rel.ro.local*`):
;; data written only by dynamic relocations, protected by PT_GNU_RELRO.
(define (relro-data? [s : (& graph.LinkSection)]) : bool
  (and
    (= s.class input.data)
    (string.is-string-prefix-at (& s.name) ".data.rel.ro" 0)
    (let
      [n : i64 (string.string-length (& s.name))]
      (or (= n 12) (= (string.char-at (& s.name) 12) '.')))))

(define (range-size [l : (& Layout)] [kind : i64]) : i64
  (- (array-ref l.ranges kind).end (array-ref l.ranges kind).start))

;; The address `offset` is loaded at.
(define (vaddr [l : (& Layout)] [offset : i64]) : i64
  (+ l.base offset))

;; The image base of `output`: an ET_EXEC is linked at GNU ld's fixed base
;; (non-PIC code holds 32-bit absolute addresses, so it must sit low).
(define (image-base [output : (& bind.Output)]) : i64
  (match output
    [(bind.DynamicExec) layout.image-base]
    [_ 0]))

;; The layout value of a graph symbol (its address less `base`), or 0 when it
;; is undefined.
(define (address-of
  [g : (& r graph.Graph)]
  [s : (& Slots)]
  [l : (& Layout)]
  [symbol : i64]) : i64
  (let
    [copy : i64 (array-ref s.copy symbol)]
    [sym : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
    (cond
      [(>= copy 0) (+ l.copy-start copy)]
      [(>= sym.section 0)
        (+ (array-ref g.sections.slots sym.section).offset sym.value)]
      [(= (layout.boundary-class sym.section) input.data)
        (layout.array-boundary (& l.arrays) sym.section)]
      [(> (table-of sym.section) 0)
        (let
          [r : layout.Range (array-ref l.tables (- (table-of sym.section) 1))]
          (if (or
            (= sym.section input.first-map)
            (= sym.section input.first-string)
            (= sym.section input.first-row))
            r.start
            r.end))]
      [(= sym.section graph.absolute) (- sym.value l.base)]
      [else 0])))

;; The address of a graph symbol, or 0 when it is undefined.
(define (symbol-vaddr
  [g : (& r graph.Graph)]
  [s : (& Slots)]
  [l : (& Layout)]
  [symbol : i64]) : i64
  (let
    [sym : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
    (if (and
      (< (array-ref s.copy symbol) 0)
      (< sym.section 0)
      (<= (layout.boundary-class sym.section) 0)
      (!= sym.section graph.absolute))
      0
      (vaddr l (address-of g s l symbol)))))

(define (got-address [l : (& Layout)] [slot : i64]) : i64
  (+ (array-ref l.ranges got).start (* slot 8)))

(define (plt-address [l : (& Layout)] [slot : i64]) : i64
  (+ (array-ref l.ranges plt).start (* (+ slot 1) 16)))

(define (got-plt-address [l : (& Layout)] [slot : i64]) : i64
  (+ (array-ref l.ranges got-plt).start (* (+ slot 3) 8)))

(import (vector.vector DynamicRelocation core) as reloc_vec)

(define (set-pc32!
  [out : (&mut (__tl_dyn-array u8))]
  [place : i64]
  [value : i64]) : graph.Status
  (when
    (or (< value -2147483648) (> value 2147483647))
    (return (Err "dynamic image: PC-relative relocation out of range")))
  (le.set-u32! out place (bit-and value 4294967295))
  (Ok))

;; A 32-bit TLS offset field.
(define (set-tls32!
  [out : (&mut (__tl_dyn-array u8))]
  [place : i64]
  [value : i64]) : graph.Status
  (when
    (or (< value -2147483648) (> value 2147483647))
    (return (Err "dynamic image: TLS offset out of range")))
  (le.set-u32! out place (bit-and value 4294967295))
  (Ok))

;; A symbol address's offset from the thread pointer (x86-64 variant II: the
;; executable's block ends at the thread pointer, rounded to its alignment).
(define (tp-offset [l : (& Layout)] [address : i64]) : i64
  (- (- address l.tls.start) (align (- l.tls.end l.tls.start) l.tls.alignment)))

(define (tls-got-address [l : (& Layout)] [s : (& Slots)] [word : i64]) : i64
  (got-address l (+ s.got-symbols.len word)))

;; Whether `out` holds `pattern` at `at`; -1 matches any byte.
(define (bytes-at?
  [out : (& (__tl_dyn-array u8))]
  [at : i64]
  [pattern : (& (Slice i64))]) : bool
  (all? [i (iterator.range 0 (length pattern))]
    (or
      (< (array-ref pattern i) 0)
      (= (array-ref pattern i) (cast (array-ref out (+ at i)) : i64)))))

(define (put-bytes!
  [out : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [bytes : (& (Slice i64))]) : unit
  (for [i (iterator.range 0 (length bytes))]
    (set! (array-ref out (+ at i)) (cast (array-ref bytes i) : u8))))

(define (relax-error [edge : (& r graph.LinkEdge)] [model : (& str)]) : graph.Status
  (Err
    (cat.str-cat
      "dynamic image: "
      (string.copy model)
      " TLS sequence at offset "
      (string.int->string edge.offset)
      " is not the gcc/clang code sequence the relaxation rewrites")))

;; General-dynamic to local-exec (`le`) or initial-exec: the 16 bytes of
;; `data16 lea x@tlsgd(%rip),%rdi; data16 data16 rex64 call __tls_get_addr`
;; (or `data16 rex64 call *__tls_get_addr@GOTPCREL(%rip)`) become
;; `mov %fs:0,%rax; lea x@tpoff(%rax),%rax` or
;; `mov %fs:0,%rax; add x@gottpoff(%rip),%rax`.
(define (relax-gd!
  [out : (&mut (__tl_dyn-array u8))]
  [section : (& r graph.LinkSection)]
  [edge : (& r graph.LinkEdge)]
  [le : bool]
  [value : i64]) : graph.Status
  (let
    [start : i64 (- (+ section.offset edge.offset) 4)]
    (unless
      (and
        (>= edge.offset 4)
        (<= (+ edge.offset 12) section.size)
        (= edge.addend -4)
        (bytes-at? out start (& (array 102 72 141 61)))
        (or
          (bytes-at? out (+ start 8) (& (array 102 102 72 232)))
          (bytes-at? out (+ start 8) (& (array 102 72 255 21)))))
      (return (relax-error edge "general-dynamic")))
    (put-bytes! out start (& (array 100 72 139 4 37 0 0 0 0 72)))
    (if le
      (begin
        (put-bytes! out (+ start 10) (& (array 141 128)))
        (set-tls32! out (+ start 12) value))
      (begin
        (put-bytes! out (+ start 10) (& (array 3 5)))
        (set-pc32! out (+ start 12) (- value (+ start 16)))))))

;; Local-dynamic to local-exec: `lea x@tlsld(%rip),%rdi; call
;; __tls_get_addr` (12 bytes) or its `call *GOT` form (13 bytes) becomes
;; `mov %fs:0,%rax` behind data16 prefixes.
(define (relax-ld!
  [out : (&mut (__tl_dyn-array u8))]
  [section : (& r graph.LinkSection)]
  [edge : (& r graph.LinkEdge)]) : graph.Status
  (let
    [start : i64 (- (+ section.offset edge.offset) 3)]
    (unless
      (and
        (>= edge.offset 3)
        (<= (+ edge.offset 9) section.size)
        (= edge.addend -4)
        (bytes-at? out start (& (array 72 141 61))))
      (return (relax-error edge "local-dynamic")))
    (cond
      [(= (cast (array-ref out (+ start 7)) : i64) 232)
        (put-bytes! out start (& (array 102 102 102 100 72 139 4 37 0 0 0 0)))
        (Ok)]
      [(and
        (<= (+ edge.offset 10) section.size)
        (bytes-at? out (+ start 7) (& (array 255 21))))
        (put-bytes!
          out
          start
          (& (array 102 102 102 102 100 72 139 4 37 0 0 0 0)))
        (Ok)]
      [else (relax-error edge "local-dynamic")])))

;; Initial-exec to local-exec: `mov x@gottpoff(%rip),%reg` becomes
;; `mov $x@tpoff,%reg` and `add x@gottpoff(%rip),%reg` becomes
;; `add $x@tpoff,%reg`.
(define (relax-ie!
  [out : (&mut (__tl_dyn-array u8))]
  [section : (& r graph.LinkSection)]
  [edge : (& r graph.LinkEdge)]
  [value : i64]) : graph.Status
  (let
    [place : i64 (+ section.offset edge.offset)]
    [ok : bool (and (>= edge.offset 3) (= edge.addend -4))]
    [rex : i64
      (if ok
        (cast (array-ref out (- place 3)) : i64)
        0)]
    [op : i64
      (if ok
        (cast (array-ref out (- place 2)) : i64)
        0)]
    [modrm : i64
      (if ok
        (cast (array-ref out (- place 1)) : i64)
        0)]
    (unless
      (and
        ok
        (or (= rex 72) (= rex 76))
        (or (= op 139) (= op 3))
        (= (bit-and modrm 199) 5))
      (return (relax-error edge "initial-exec")))
    (set!
      (array-ref out (- place 3))
      (cast
        (if (= rex 76)
          73
          72)
        : u8))
    (set!
      (array-ref out (- place 2))
      (cast
        (if (= op 139)
          199
          129)
        : u8))
    (set!
      (array-ref out (- place 1))
      (cast (bit-or 192 (bit-and (shr modrm 3) 7)) : u8))
    (set-tls32! out place value)))

;; One TLS edge by its planned model.
(define (patch-tls!
  [out : (&mut (__tl_dyn-array u8))]
  [s : (& Slots)]
  [l : (& Layout)]
  [section : (& r graph.LinkSection)]
  [edge : (& r graph.LinkEdge)]
  [form : i64]
  [target : i64]
  [value : i64]) : graph.Status
  (let
    [place : i64 (+ section.offset edge.offset)]
    [kind : i64 edge.kind]
    [tpoff : i64 (tp-offset l value)]
    [dtpoff : i64 (- value l.tls.start)]
    (cond
      [(= form bind.form-tls-dtpoff)
        (if (= kind 17)
          (begin
            (le.set-u64! out place (+ dtpoff edge.addend))
            (Ok))
          (set-tls32! out place (+ dtpoff edge.addend)))]
      [(and (= form bind.form-tls-le) (= kind 18))
        (le.set-u64! out place (+ tpoff edge.addend))
        (Ok)]
      [(and (= form bind.form-tls-le) (or (= kind 23) (= kind 21)))
        (set-tls32! out place (+ tpoff edge.addend))]
      [(and (= form bind.form-tls-le) (= kind 22))
        (relax-ie! out section edge tpoff)]
      [(and (= form bind.form-tls-le) (= kind 19))
        (relax-gd! out section edge true tpoff)]
      [(and (= form bind.form-tls-le) (= kind 20)) (relax-ld! out section edge)]
      [(and (= form bind.form-tls-ie) (= kind 22))
        (set-pc32!
          out
          place
          (-
            (+ (tls-got-address l s (array-ref s.tls-ie target)) edge.addend)
            place))]
      [(and (= form bind.form-tls-ie) (= kind 19))
        (relax-gd!
          out
          section
          edge
          false
          (tls-got-address l s (array-ref s.tls-ie target)))]
      [(and (= form bind.form-tls-gd) (= kind 19))
        (set-pc32!
          out
          place
          (-
            (+ (tls-got-address l s (array-ref s.tls-gd target)) edge.addend)
            place))]
      [(and (= form bind.form-tls-ld) (= kind 20))
        (set-pc32!
          out
          place
          (- (+ (tls-got-address l s s.tls-ld) edge.addend) place))]
      [else
        (Err
          (cat.str-cat
            "dynamic image: TLS relocation type "
            (string.int->string kind)
            " in "
            (string.copy (& section.name))
            " has no planned model"))])))

;; Apply one edge of a placed section by its planned form.
(define (patch!
  [out : (&mut (__tl_dyn-array u8))]
  [relative : (&mut reloc_vec.Vec)]
  [symbolic : (&mut reloc_vec.Vec)]
  [g : (& r graph.Graph)]
  [p : (& bind.Plan)]
  [s : (& Slots)]
  [l : (& Layout)]
  [dynsym-index : (& (__tl_dyn-array i64))]
  [section : (& r graph.LinkSection)]
  [e : i64]) : graph.Status
  (let
    [edge : (& r graph.LinkEdge) (& (array-ref g.edges.slots e))]
    [target : i64 (array-ref s.canonical edge.symbol)]
    [form : i64 (bind.edge-form p e)]
    [place : i64 (+ section.offset edge.offset)]
    [value : i64 (address-of g s l target)]
    [width : i64
      (if (or
        (= edge.kind 1)
        (= edge.kind 24)
        (= edge.kind 25)
        (= edge.kind 17)
        (= edge.kind 18))
        8
        4)]
    (unless
      (and (>= edge.offset 0) (<= edge.offset (- section.size width)))
      (return (Err "dynamic image: relocation field outside its section")))
    (cond
      [(= edge.kind 0) (Ok)]
      ;; A relaxed TLS sequence's `__tls_get_addr` call, already rewritten.
      [(= form bind.form-none) (Ok)]
      [(>= form bind.form-tls-le)
        (patch-tls! out s l section edge form target value)]
      [(= edge.kind 1)
        (cond
          [(= form bind.form-relative)
            (reloc_vec.push-ref!
              relative
              (DynamicRelocation place r-relative 0 (+ value edge.addend)))
            (le.set-u64! out place (+ (symbol-vaddr g s l target) edge.addend))
            (Ok)]
          [(= form bind.form-symbolic)
            (reloc_vec.push-ref!
              symbolic
              (DynamicRelocation
                place
                r-64
                (array-ref dynsym-index (array-ref s.row target))
                edge.addend))
            (le.set-u64! out place 0)
            (Ok)]
          [else
            (le.set-u64! out place (+ (symbol-vaddr g s l target) edge.addend))
            (Ok)])]
      [(or (= edge.kind 2) (= edge.kind 4))
        (set-pc32!
          out
          place
          (-
            (+
              (if (= form bind.form-plt)
                (plt-address l (array-ref s.plt target))
                value)
              edge.addend)
            place))]
      [(= edge.kind 24)
        (le.set-u64! out place (- (+ value edge.addend) place))
        (Ok)]
      [(got-kind? edge.kind)
        (let
          [relax : i64 (relaxation.edge-relaxation g p section e)]
          (cond
            [(= relax relaxation.relax-none)
              (set-pc32!
                out
                place
                (-
                  (+ (got-address l (array-ref s.got target)) edge.addend)
                  place))]
            [(relaxation.relax! out place relax value edge.addend) (Ok)]
            [else (Err "dynamic image: PC-relative relocation out of range")]))]
      [(= edge.kind 25)
        (le.set-u64!
          out
          place
          (-
            (+ value edge.addend)
            (if (> (range-size l got-plt) 0)
              (array-ref l.ranges got-plt).start
              (array-ref l.ranges got).start)))
        (Ok)]
      [(= edge.kind 26)
        (set-pc32!
          out
          place
          (-
            (+
              (if (> (range-size l got-plt) 0)
                (array-ref l.ranges got-plt).start
                (array-ref l.ranges got).start)
              edge.addend)
            place))]
      ;; R_X86_64_32 zero-extends and R_X86_64_32S sign-extends; only an
      ;; ET_EXEC has them (the binding plan rejects them otherwise), and an
      ;; imported function's address is its canonical PLT entry.
      [(or (= edge.kind 10) (= edge.kind 11))
        (let
          [field : i64
            (+
              (if (= form bind.form-plt)
                (vaddr l (plt-address l (array-ref s.plt target)))
                (symbol-vaddr g s l target))
              edge.addend)]
          (unless
            (if (= edge.kind 10)
              (and (>= field 0) (<= field 4294967295))
              (and (>= field -2147483648) (<= field 2147483647)))
            (return
              (Err "dynamic image: 32-bit absolute relocation out of range")))
          (le.set-u32! out place (bit-and field 4294967295))
          (Ok))]
      [else
        (Err
          (cat.str-cat
            "dynamic image: relocation type "
            (string.int->string edge.kind)
            " in "
            (string.copy (& section.name))
            " at offset "
            (string.int->string edge.offset)
            " is not supported"))])))

(define (phdr!
  [out : (&mut (__tl_dyn-array u8))]
  [i : i64]
  [s : (& ImageSegment)]) : unit
  (let
    [at : i64 (+ 64 (* 56 i))]
    (le.set-u32! out at (loader.segment-type s.segment))
    (le.set-u32! out (+ at 4) (loader.segment-flags s.segment))
    (le.set-u64! out (+ at 8) s.offset)
    (le.set-u64! out (+ at 16) s.address)
    (le.set-u64! out (+ at 24) s.address)
    (le.set-u64! out (+ at 32) s.file-size)
    (le.set-u64! out (+ at 40) s.memory-size)
    (le.set-u64! out (+ at 48) s.alignment)))

;; The loader plan's program headers over the layout: its four PT_LOADs are
;; the headers and tables, text, read-only data and the writable segment.
;; The four PT_LOADs: headers and tables, text, read-only data and the
;; writable segment.
(define (load-range [l : (& Layout)] [k : i64]) : layout.Range
  (match k
    [0 (layout.Range 0 (array-ref l.ranges rela-plt).end page)]
    [1
      (layout.Range
        (array-ref l.ranges plt).start
        (array-ref l.ranges text).end
        page)]
    [2
      (layout.Range
        (array-ref l.ranges rodata).start
        (array-ref l.ranges sframe-table).end
        page)]
    [_ (layout.Range l.writable-start (array-ref l.ranges bss).end page)]))

;; Segment types the loader plan does not list: PT_TLS, PT_GNU_EH_FRAME and
;; PT_GNU_SFRAME, present when the image has the matching tables.
(define pt-tls : i64
  7)
(define pt-gnu-eh-frame : i64
  1685382480)
(define pt-gnu-sframe : i64
  1685382484)

;; The content segments in header order, as (kind, type, flags); a section
;; with no bytes has none.
(define content-kinds : (Array i64 3)
  (array tdata eh-frame-hdr sframe-table))

(define (content-range [l : (& Layout)] [k : i64]) : layout.Range
  (if (= k 0)
    l.tls
    (array-ref l.ranges (array-ref content-kinds k))))

(define (content-type [k : i64]) : i64
  (match k
    [0 pt-tls]
    [1 pt-gnu-eh-frame]
    [_ pt-gnu-sframe]))

;; A PT_LOAD with nothing in it (no read-only data, say) is left out, as
;; GNU ld does. The content segments follow the loader plan's.
(define (segments-of [plan : (& loader.LoaderPlan)] [l : (& Layout)]) : (__tl_dyn-array
    ImageSegment)
  (let
    [all : (__tl_dyn-array ImageSegment) (planned-segments plan l)]
    [kept : i64 0]
    (for [i (iterator.range 0 (array-length all))]
      (unless (empty-load? (& (array-ref all i))) (+= kept 1)))
    (let
      [out : (__tl_dyn-array ImageSegment)
        (__tl_make-array ImageSegment (+ kept (content-count l)))]
      [at : i64 0]
      (for [i (iterator.range 0 (array-length all))]
        (unless
          (empty-load? (& (array-ref all i)))
          (set! (array-ref out at) (array-ref all i))
          (+= at 1)))
      (for [k (iterator.range 0 3)]
        (let
          [r : layout.Range (content-range l k)]
          [size : i64 (- r.end r.start)]
          (when
            (> size 0)
            (set!
              (array-ref out at)
              (ImageSegment
                (bit-or (shl (content-type k) 3) loader.pf-r)
                r.start
                r.start
                (if (= k 0)
                  (range-size l tdata)
                  size)
                size
                r.alignment))
            (+= at 1))))
      (for [i (iterator.range 0 (array-length out))]
        (set! (array-ref out i).address (vaddr l (array-ref out i).address)))
      out)))

(define (content-count [l : (& Layout)]) : i64
  (let
    [n : i64 0]
    (for [k (iterator.range 0 3)]
      (let
        [r : layout.Range (content-range l k)]
        (when (> r.end r.start) (+= n 1))))
    n))

(define (empty-load? [s : (& ImageSegment)]) : bool
  (and (= (loader.segment-type s.segment) loader.pt-load) (= s.memory-size 0)))

(define (planned-segments [plan : (& loader.LoaderPlan)] [l : (& Layout)]) : (__tl_dyn-array
    ImageSegment)
  (let
    [n : i64 (array-length plan.segments)]
    [out : (__tl_dyn-array ImageSegment) (__tl_make-array ImageSegment n)]
    [loads : i64 0]
    [headers : i64 (+ n (content-count l))]
    (for [k (iterator.range 0 4)]
      (let
        [r : layout.Range (load-range l k)]
        (when (= r.end r.start) (-= headers 1))))
    (for [i (iterator.range 0 n)]
      (let
        [segment : i64 (array-ref plan.segments i)]
        [kind : i64 (loader.segment-type segment)]
        [r : layout.Range
          (cond
            [(= kind loader.pt-phdr) (layout.Range 64 (+ 64 (* 56 headers)) 8)]
            [(= kind loader.pt-interp) (array-ref l.ranges interp)]
            [(= kind loader.pt-dynamic) (array-ref l.ranges dynamic-section)]
            [(= kind loader.pt-gnu-relro)
              (layout.Range l.writable-start l.relro-end 1)]
            [(= kind loader.pt-load) (load-range l loads)]
            [else (layout.Range 0 0 16)])]
        [memory : i64 (- r.end r.start)]
        [file : i64
          (cond
            [(= kind loader.pt-gnu-stack) 0]
            [(and (= kind loader.pt-load) (= loads 3)) (- l.file-end r.start)]
            [else memory])]
        (set!
          (array-ref out i)
          (ImageSegment
            segment
            r.start
            r.start
            file
            memory
            (if (= kind loader.pt-load)
              page
              (if (> r.alignment 0)
                r.alignment
                1))))
        (when (= kind loader.pt-load) (+= loads 1))))
    out))

(define (copy-bytes!
  [out : (&mut (__tl_dyn-array u8))]
  [at : i64]
  [bytes : (& (__tl_dyn-array u8))]) : unit
  (for [i (iterator.range 0 (array-length bytes))]
    (set! (array-ref out (+ at i)) (array-ref bytes i))))

(define (rela-bytes [rows : (& r reloc_vec.Vec)]) : (__tl_dyn-array u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 (* rows.len 24))]
    (for [i (iterator.range 0 rows.len)]
      (let
        [r : (& r DynamicRelocation) (& (array-ref rows.slots i))]
        (le.set-u64! (&mut out) (* i 24) r.offset)
        (le.set-u64!
          (&mut out)
          (+ (* i 24) 8)
          (bit-or (shl r.symbol 32) r.kind))
        (le.set-u64! (&mut out) (+ (* i 24) 16) r.addend)))
    out))

;; `rows` with each r_offset, and each RELATIVE addend, mapped to an address.
(define (relocated [l : (& Layout)] [rows : (& r reloc_vec.Vec)]) : reloc_vec.Vec
  (let
    [out : reloc_vec.Vec (reloc_vec.new)]
    (for [i (iterator.range 0 rows.len)]
      (let
        [r : (& r DynamicRelocation) (& (array-ref rows.slots i))]
        (reloc_vec.push-ref!
          (&mut out)
          (DynamicRelocation
            (vaddr l r.offset)
            r.kind
            r.symbol
            (if (= r.kind r-relative)
              (vaddr l r.addend)
              r.addend)))))
    out))

(define (rows-array [rows : (& r reloc_vec.Vec)]) : (__tl_dyn-array
    DynamicRelocation)
  (let
    [out : (__tl_dyn-array DynamicRelocation)
      (__tl_make-array DynamicRelocation rows.len)]
    (for [i (iterator.range 0 rows.len)]
      (set! (array-ref out i) (array-ref rows.slots i)))
    out))

;; PLT0 pushes .got.plt[1] and jumps through .got.plt[2]; entry `i` jumps
;; through its .got.plt slot, which before binding holds the `push`.
(define (plt-bytes [l : (& Layout)] [count : i64]) : (__tl_dyn-array u8)
  (let
    [base : i64 (array-ref l.ranges plt).start]
    [table : i64 (array-ref l.ranges got-plt).start]
    [out : (__tl_dyn-array u8) (__tl_make-array u8 (* (+ count 1) 16))]
    (set! (array-ref out 0) (cast 255 : u8))
    (set! (array-ref out 1) (cast 53 : u8))
    (le.set-u32! (&mut out) 2 (- (+ table 8) (+ base 6)))
    (set! (array-ref out 6) (cast 255 : u8))
    (set! (array-ref out 7) (cast 37 : u8))
    (le.set-u32! (&mut out) 8 (- (+ table 16) (+ base 12)))
    (le.set-u32! (&mut out) 12 4202255)
    (for [i (iterator.range 0 count)]
      (let
        [at : i64 (* (+ i 1) 16)]
        (set! (array-ref out at) (cast 255 : u8))
        (set! (array-ref out (+ at 1)) (cast 37 : u8))
        (le.set-u32!
          (&mut out)
          (+ at 2)
          (- (got-plt-address l i) (+ base (+ at 6))))
        (set! (array-ref out (+ at 6)) (cast 104 : u8))
        (le.set-u32! (&mut out) (+ at 7) i)
        (set! (array-ref out (+ at 11)) (cast 233 : u8))
        (le.set-u32!
          (&mut out)
          (+ at 12)
          (bit-and (- base (+ base (+ at 16))) 4294967295))))
    out))

(defenum EntryResult
  (Ok i64)
  (Err String))

(define (entry-of [g : (& r graph.Graph)] [executable : bool] [name : (& str)]) : EntryResult
  (when
    (and (not executable) (= (string.string-length name) 0))
    (return (Ok 0)))
  (let
    [symbol : i64 (graph.global g name)]
    (when
      (< symbol 0)
      (return
        (Err (cat.str-cat "dynamic image: missing entry " (string.copy name)))))
    (let
      [s : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
      (unless
        (and
          (>= s.section 0)
          (= (array-ref g.sections.slots s.section).class input.code))
        (return (Err "dynamic image: entry outside executable code")))
      (Ok (+ (array-ref g.sections.slots s.section).offset s.value)))))

;; The address of the defined code symbol `name`, or -1: DT_INIT names `_init`
;; and DT_FINI `_fini` when an input (crti) defines them, as GNU ld does.
(define (code-address [g : (& r graph.Graph)] [name : (& str)]) : i64
  (let
    [symbol : i64 (graph.global g name)]
    (if (< symbol 0)
      -1
      (let
        [s : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots symbol))]
        (if (and
          (>= s.section 0)
          (= (array-ref g.sections.slots s.section).class input.code))
          (+ (array-ref g.sections.slots s.section).offset s.value)
          -1)))))

;; The .dynamic tags whose value is an address; each is written as a layout
;; value and mapped by `vaddr`.
(define address-tags : (Array i64 13)
  (array
    dynamic.dt-init
    dynamic.dt-fini
    dynamic.dt-preinit-array
    dynamic.dt-init-array
    dynamic.dt-fini-array
    dynamic.dt-gnu-hash
    dynamic.dt-strtab
    dynamic.dt-symtab
    dynamic.dt-pltgot
    dynamic.dt-jmprel
    dynamic.dt-rela
    dynamic.dt-verneed
    dynamic.dt-versym))

(define (address-tag? [tag : i64]) : bool
  (any? [i (iterator.range 0 (array-length address-tags))]
    (= (array-ref address-tags i) tag)))

(define (dynamic-row
  [rows : (&mut (__tl_dyn-array dynamic.DynamicEntry))]
  [count : (&mut i64)]
  [tag : i64]
  [value : i64]) : unit
  (set!
    (array-ref rows (deref count))
    (dynamic.DynamicEntry tag (cast value : u64)))
  (set! (deref count) (+ (deref count) 1)))

(define (output-of [output : (& bind.Output)]) : bind.Output
  (match output
    [(bind.Pie) (bind.Pie)]
    [(bind.DynamicExec) (bind.DynamicExec)]
    [(bind.Dso) (bind.Dso)]))

;; Root every input section (no section GC) and mark.
(define (select-all! [g : (&mut r graph.Graph)]) : graph.Status
  (for [i (iterator.range 0 g.sections.len)]
    (let
      [class : i64 (array-ref g.sections.slots i).class]
      (when
        (or
          (and (> class 0) (< class input.backtrace-map))
          (= class input.tdata))
        (graph.root! g i (gc.RetainAll)))))
  (graph.mark! g))

;; Tables this writer does not write fail closed rather than being dropped:
;; an input .eh_frame_hdr, and the backtrace map outside an ET_EXEC, whose
;; rows hold absolute addresses at the static image base.
(define (unsupported-reason [class : i64] [exec : bool]) : String
  (cond
    [(= class input.unwind-index)
      "TypeLisp's static tables are not written into a dynamic image"]
    [(and
        (not exec)
        (or (= class input.backtrace-map) (= class input.backtrace-strings)))
      "TypeLisp's backtrace map is written only into a dynamic ET_EXEC"]
    [else ""]))

(define (reject-tables [g : (& r graph.Graph)] [exec : bool]) : graph.Status
  (for [i (iterator.range 0 g.sections.len)]
    (let
      [s : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
      [why : String (unsupported-reason s.class exec)]
      (when
        (and
          (> (string.string-length (& why)) 0)
          (> s.size 0)
          (graph.section-live? g s))
        (return
          (Err
            (cat.str-cat "dynamic image: " (string.copy (& s.name)) ": " why))))))
  (Ok))

(define (codec-error [check : (& dynamic.DynamicCheck)]) : String
  (cat.str-cat
    "dynamic image: table encoding failed at "
    (string.copy (& check.error.field))))

;; The backtrace map's and strings' boundaries, as the static image gives them.
(define (provide-backtrace-bounds! [g : (&mut r graph.Graph)]) : graph.Status
  (try
    (layout.provide-boundary!
      g
      "__start_tl_backtrace_map_data"
      input.first-map
      0))
  (try
    (layout.provide-boundary! g "__stop_tl_backtrace_map_data" input.past-map 0))
  (try
    (layout.provide-boundary!
      g
      "__start_tl_backtrace_string_data"
      input.first-string
      0))
  (layout.provide-boundary!
    g
    "__stop_tl_backtrace_string_data"
    input.past-string
    0))

;; Link the graph's objects, already added and resolved, against the
;; selection's DSOs into a PIE, ET_EXEC or DSO image.
(define (link!
  [g : (&mut r graph.Graph)]
  [policy : (& r bind.Policy)]
  [providers : (& r (Slice bind.Provider))]
  [selection : (& r select.DsoSelection)]
  [plan : (& loader.LoaderPlan)]
  [entry-name : (& str)]) : ImageResult
  (unless
    plan.dynamic
    (return
      (fail "the loader plan is static; a static image has no dynamic tables")))
  (let
    [executable : bool (bind.executable? (& plan.output))]
    (unless
      (match (& policy.output)
        [(bind.Pie)
          (match (& plan.output)
            [(bind.Pie) true]
            [_ false])]
        [(bind.DynamicExec)
          (match (& plan.output)
            [(bind.DynamicExec) true]
            [_ false])]
        [(bind.Dso) (not executable)])
      (return (fail "binding policy and loader plan disagree on the output")))
    (match (select-all! g)
      [(Ok) unit]
      [(Err why) (return (Err why))])
    (match (reject-tables g (not (bind.position-independent? (& plan.output))))
      [(Ok) unit]
      [(Err why) (return (Err why))])
    (match (backtrace.prepare! g)
      [(Ok) unit]
      [(Err why) (return (fail why))])
    ;; GNU's linker boundaries; `address-of` resolves only the constructor
    ;; arrays' and section-relative ones, so any other fails closed here.
    (match (layout.provide-boundaries! g)
      [(Ok) unit]
      [(Err why) (return (fail why))])
    ;; As in the static image, only a surviving abort row table provides its
    ;; boundaries; the rows end the read-only data (`place!`).
    (when
      (any? [i (iterator.range 0 g.sections.len)]
        (let
          [sec : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
          (and (= sec.class input.abort-rows) (graph.section-live? g sec))))
      (match (layout.provide-boundary!
        g
        "__start_tl_abort_sites"
        input.first-row
        0)
        [(Ok) unit]
        [(Err why) (return (fail why))])
      (match (layout.provide-boundary!
        g
        "__stop_tl_abort_sites"
        input.past-rows
        0)
        [(Ok) unit]
        [(Err why) (return (fail why))]))
    (when
      (any? [i (iterator.range 0 g.sections.len)]
        (let
          [sec : (& r graph.LinkSection) (& (array-ref g.sections.slots i))]
          (and (= sec.class input.backtrace-map) (graph.section-live? g sec))))
      (match (provide-backtrace-bounds! g)
        [(Ok) unit]
        [(Err why) (return (fail why))]))
    (graph.resolve-winners! g)
    (for [i (iterator.range 0 g.symbols.len)]
      (let
        [sym : (& r graph.LinkSymbol) (& (array-ref g.symbols.slots i))]
        [class : i64 (layout.boundary-class sym.section)]
        (when
          (and (> class 0) (!= class input.data) (= (table-of sym.section) 0))
          (return
            (fail
              (cat.str-cat
                "linker boundary "
                (string.copy (& sym.name))
                " has no address in a dynamic image"))))))
    ;; The static writer's merged unwind and SFrame tables, sized before
    ;; layout and relocated once the code is placed.
    (let
      [frames : unwind.Prepared
        (match (unwind.prepare! g)
          [(Ok f) f]
          [(Err why) (return (fail why))])]
      [tables : sframe.Prepared
        (match (sframe.prepare! g)
          [(Ok t) t]
          [(Err why) (return (fail why))])]
      (match (bind.plan g policy providers true)
        [(Ok p)
          (match (write!
            g
            (& p)
            providers
            selection
            plan
            executable
            entry-name
            (& frames)
            tables)
            [(Ok written) (validated written plan)]
            [(Err why) (Err why)])]
        [(Err why) (Err why)]))))

;; The written bytes pass #7447's independent validator under the policy the
;; loader plan states, or the image is not returned.
(define (validated [written : DynamicImage] [plan : (& loader.LoaderPlan)]) : ImageResult
  (let
    [needed : (__tl_dyn-array String)
      (__tl_make-array String (array-length written.needed))]
    (for [k (iterator.range 0 (array-length needed))]
      (set! (array-ref needed k) (string.copy (& (array-ref written.needed k)))))
    (let
      [report : validate.Report
        (validate.validate
          (& written.bytes)
          (&
            (validate.Policy
              (match (& written.output)
                [(bind.Dso) (validate.Shared)]
                [(bind.DynamicExec) (validate.Exec)]
                [(bind.Pie) (validate.Pie)])
              (string.copy (& plan.interpreter))
              needed
              (if (= (string.string-length (& plan.runpath)) 0)
                (validate.NoRunpath)
                (validate.ExactRunpath (string.copy (& plan.runpath))))
              plan.relro
              (or
                (!= (bit-and plan.flags dynamic.df-bind-now) (cast 0 : u64))
                (!= (bit-and plan.flags-1 dynamic.df-1-now) (cast 0 : u64))))))]
      (if (= report.count 0)
        (Ok written)
        (let
          [d : validate.Diagnostic (array-ref report.items 0)]
          (fail
            (cat.str-cat
              "validator rejected the image: "
              (validate.reason-name (& d.reason))
              " at "
              (string.int->string d.index)
              " (value "
              (string.int->string d.value)
              ")")))))))

(define (write!
  [g : (&mut r graph.Graph)]
  [p : (& r bind.Plan)]
  [providers : (& r (Slice bind.Provider))]
  [selection : (& r select.DsoSelection)]
  [plan : (& loader.LoaderPlan)]
  [executable : bool]
  [entry-name : (& str)]
  [frames : (& unwind.Prepared)]
  [tables : sframe.Prepared]) : ImageResult
  (let
    [s : Slots (plan-slots g p providers)]
    [rows : (__tl_dyn-array Row) (rows-of g p providers)]
    [needs : Needs
      (match (plan-needs! (&mut rows) selection providers)
        [(Ok value) value]
        [(Err why) (return (fail why))])]
    [needed : i64 selection.needed.len]
    [count : i64 (array-length rows)]
    [undefined : i64 1]
    (while (and
      (< undefined count)
      (not (hashed? p (& (array-ref rows undefined)))))
      (+= undefined 1))
    (for [i (iterator.range undefined count)]
      (unless
        (hashed? p (& (array-ref rows i)))
        (return
          (fail
            "binding plan orders an undefined .dynsym row after a definition"))))
    ;; The image writes no version definitions, so an exported `name@V`
    ;; definition has no version to carry.
    (for [i (iterator.range 1 count)]
      (let
        [row : (& rows Row) (& (array-ref rows i))]
        (when
          (and
            (not row.bound)
            (>= (string.index-of-byte (& row.name) 0 (cast 64 : u8)) 0))
          (return
            (fail
              (cat.str-cat
                "versioned definition `"
                (string.copy (& row.name))
                "` needs a version definition, which this image does not write"))))))
    ;; .dynstr: soname and runpath first, so the loader table's offsets hold,
    ;; then DT_NEEDED names, symbol names and version names.
    (let
      [strings : (__tl_dyn-array String)
        (__tl_make-array String (+ (+ (+ 2 needed) count) needs.count))]
      [check : dynamic.DynamicCheck
        (dynamic.new-check (& (dynamic.default-limits)))]
      (set! (array-ref strings 0) (string.copy (& plan.soname)))
      (set! (array-ref strings 1) (string.copy (& plan.runpath)))
      (for [k (iterator.range 0 needed)]
        (set!
          (array-ref strings (+ 2 k))
          (string.copy (& (array-ref selection.needed.slots k).name))))
      (for [i (iterator.range 0 count)]
        (set!
          (array-ref strings (+ (+ 2 needed) i))
          (dynamic-name (& (array-ref rows i)))))
      (for [k (iterator.range 0 needed)]
        (let
          [vs : (& r select.NeededProvider)
            (& (array-ref selection.needed.slots k))]
          (for [v (iterator.range 0 vs.versions.len)]
            (let
              [index : i64 (array-ref (array-ref needs.index k) v)]
              (when
                (> index 0)
                (set!
                  (array-ref strings (+ (+ (+ 2 needed) count) (- index 2)))
                  (string.copy (& (array-ref vs.versions.slots v).name))))))))
      (let
        [table : dynamic.Dynstr
          (dynamic.encode-dynstr (& strings) (&mut check))]
        [loader-table : loader.LoaderTable
          (loader.loader-table plan (&mut check))]
        (unless check.ok (return (Err (codec-error (& check)))))
        (unless
          (and
            (=
              (array-ref table.names 0).offset
              (array-ref loader-table.strings.names 0).offset)
            (=
              (array-ref table.names 1).offset
              (array-ref loader-table.strings.names 1).offset))
          (return (fail "loader strings moved in .dynstr")))
        (write-tables!
          g
          p
          (& s)
          (& rows)
          (& needs)
          (& table)
          (& loader-table)
          selection
          plan
          executable
          entry-name
          undefined
          frames
          tables)))))

(define (write-tables!
  [g : (&mut r graph.Graph)]
  [p : (& r bind.Plan)]
  [s : (& Slots)]
  [rows : (& r (__tl_dyn-array Row))]
  [needs : (& r Needs)]
  [table : (& dynamic.Dynstr)]
  [loader-table : (& loader.LoaderTable)]
  [selection : (& r select.DsoSelection)]
  [plan : (& loader.LoaderPlan)]
  [executable : bool]
  [entry-name : (& str)]
  [undefined : i64]
  [frames : (& unwind.Prepared)]
  [tables : sframe.Prepared]) : ImageResult
  (let
    [needed : i64 selection.needed.len]
    [count : i64 (array-length rows)]
    [check : dynamic.DynamicCheck
      (dynamic.new-check (& (dynamic.default-limits)))]
    [spans : (__tl_dyn-array elf.ElfSpan) (__tl_make-array elf.ElfSpan count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref spans i) (array-ref table.names (+ (+ 2 needed) i))))
    ;; .gnu.hash orders the definitions by bucket; every later table uses the
    ;; hashed row order.
    (let
      [hashed : i64 (- count undefined)]
      [buckets : i64
        (if (< hashed 4)
          1
          (/ hashed 4))]
      [bloom : i64 1]
      (while (< (* bloom 8) hashed)
        (set! bloom (* bloom 2)))
      (let
        [order : (__tl_dyn-array i64)
          (dynamic.gnu-hash-order
            (& table.bytes)
            (& spans)
            undefined
            buckets
            (&mut check))]
        [sorted : (__tl_dyn-array elf.ElfSpan)
          (__tl_make-array elf.ElfSpan count)]
        [index : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        (unless check.ok (return (Err (codec-error (& check)))))
        (for [i (iterator.range 0 count)]
          (set! (array-ref sorted i) (array-ref spans (array-ref order i)))
          (set! (array-ref index (array-ref order i)) i))
        (let
          [hash : (__tl_dyn-array u8)
            (dynamic.encode-gnu-hash
              (& table.bytes)
              (& sorted)
              (& (dynamic.GnuHashParams buckets undefined bloom 6))
              (&mut check))]
          [version-names : (__tl_dyn-array i64)
            (__tl_make-array i64 needs.count)]
          [files : (__tl_dyn-array i64) (__tl_make-array i64 needed)]
          [versym : (__tl_dyn-array u16) (__tl_make-array u16 count)]
          (unless check.ok (return (Err (codec-error (& check)))))
          (for [i (iterator.range 0 needs.count)]
            (set!
              (array-ref version-names i)
              (array-ref table.names (+ (+ (+ 2 needed) count) i)).offset))
          (for [k (iterator.range 0 needed)]
            (set! (array-ref files k) (array-ref table.names (+ 2 k)).offset))
          (for [i (iterator.range 0 count)]
            (set!
              (array-ref versym i)
              (cast (array-ref rows (array-ref order i)).version : u16)))
          (set! (array-ref versym 0) (cast 0 : u16))
          (let
            [vneed : versions.VersionSection
              (version-needs needs (& files) (& version-names))]
            [verneed-count : i64 vneed.records.len]
            [version-bytes : versions.VersionBytes
              (if (> needs.count 0)
                (match (versions.encode
                  (&
                    (versions.Versions
                      versym
                      (versions.VersionSection
                        (__tl_make-array u8 0)
                        (record_vec.new))
                      vneed))
                  (& table.bytes)
                  false
                  (versions.default-limits))
                  [(Ok bytes) bytes]
                  [(Err why)
                    (return
                      (fail
                        (cat.str-cat
                          "version encoding failed at "
                          (string.copy (& why.field)))))])
                (versions.VersionBytes
                  (__tl_make-array u8 0)
                  (__tl_make-array u8 0)
                  (__tl_make-array u8 0)))]
            (emit!
              g
              p
              s
              rows
              table
              loader-table
              selection
              plan
              executable
              entry-name
              undefined
              (& index)
              (& hash)
              (& version-bytes)
              verneed-count
              frames
              tables)))))))

(define (emit!
  [g : (&mut r graph.Graph)]
  [p : (& r bind.Plan)]
  [s : (& Slots)]
  [rows : (& r (__tl_dyn-array Row))]
  [table : (& dynamic.Dynstr)]
  [loader-table : (& loader.LoaderTable)]
  [selection : (& r select.DsoSelection)]
  [plan : (& loader.LoaderPlan)]
  [executable : bool]
  [entry-name : (& str)]
  [undefined : i64]
  [index : (& (__tl_dyn-array i64))]
  [hash : (& (__tl_dyn-array u8))]
  [version-bytes : (& versions.VersionBytes)]
  [verneed-count : i64]
  [frames : (& unwind.Prepared)]
  [tables : sframe.Prepared]) : ImageResult
  (let
    [needed : i64 selection.needed.len]
    [count : i64 (array-length rows)]
    [nplt : i64 s.plt-symbols.len]
    [relocations : i64
      (+ (+ (+ s.relative s.symbolic) (copy-relocations p)) s.tls-relocs)]
    [contents : i64
      (+
        (+
          (if (tls-template? g)
            1
            0)
          (if (>= frames.header 0)
            1
            0))
        (if (>= tables.section 0)
          1
          0))]
    ;; DT_NEEDED rows, the loader's rows, the table tags, DT_INIT and DT_FINI
    ;; and the three constructor arrays with their sizes, then DT_NULL.
    [dynamic-rows : i64 (+ (+ needed (array-length loader-table.entries)) 26)]
    [sizes : (Array i64 22) (make-array i64 22)]
    (set!
      (array-ref sizes interp)
      (if executable
        (+ (string.string-length (& plan.interpreter)) 1)
        0))
    (set! (array-ref sizes gnu-hash) (array-length hash))
    (set! (array-ref sizes dynsym) (* count 24))
    (set! (array-ref sizes dynstr) (array-length table.bytes))
    (set! (array-ref sizes versym) (array-length version-bytes.symbols))
    (set! (array-ref sizes verneed) (array-length version-bytes.needs))
    (set! (array-ref sizes rela-dyn) (* relocations 24))
    (set! (array-ref sizes rela-plt) (* nplt 24))
    (set!
      (array-ref sizes plt)
      (if (> nplt 0)
        (* (+ nplt 1) 16)
        0))
    (set! (array-ref sizes dynamic-section) (* (+ dynamic-rows 1) 16))
    (set! (array-ref sizes got) (* (+ s.got-symbols.len s.tls-words) 8))
    (set!
      (array-ref sizes got-plt)
      (if (> nplt 0)
        (* (+ nplt 3) 8)
        0))
    (let
      [l : Layout
        (match (place!
          g
          (image-base (& plan.output))
          (& sizes)
          (+ (array-length plan.segments) contents)
          plan.relro
          s.copy-size
          s.copy-align)
          [(Ok l) l]
          [(Err why) (return (fail why))])]
      [entry : i64
        (match (entry-of g executable entry-name)
          [(Ok at) at]
          [(Err why) (return (Err why))])]
      [_
        (unless
          (= (content-count (& l)) contents)
          (return (fail "content segments differ from their plan")))]
      [_
        (match (unwind.relocate!
          g
          (array-ref l.ranges text).start
          l.base
          frames)
          [(Ok) unit]
          [(Err why) (return (fail why))])]
      [_
        (match (sframe.relocate!
          g
          (array-ref l.ranges text).start
          l.base
          tables)
          [(Ok) unit]
          [(Err why) (return (fail why))])]
      [present : (__tl_dyn-array i64) (__tl_make-array i64 section-kinds)]
      [shown : i64 1]
      (for [kind (iterator.range 0 section-kinds)]
        (when
          (> (range-size (& l) kind) 0)
          (set! (array-ref present kind) shown)
          (+= shown 1)))
      (let
        [dynsym-index : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [symbols : (__tl_dyn-array dynamic.DynamicSymbol)
          (__tl_make-array dynamic.DynamicSymbol count)]
        [image-symbols : (__tl_dyn-array ImageSymbol)
          (__tl_make-array ImageSymbol count)]
        (for [i (iterator.range 0 count)]
          (set! (array-ref dynsym-index i) (array-ref index i)))
        (for [i (iterator.range 1 count)]
          (let
            [row : (& r Row) (& (array-ref rows i))]
            [symbol : i64
              (if (>= row.symbol 0)
                row.symbol
                row.copy-of)]
            [sym : (& r graph.LinkSymbol)
              (& (array-ref g.symbols.slots symbol))]
            [copied : bool (>= (array-ref s.copy symbol) 0)]
            [section : i64
              (cond
                [(not row.defined) 0]
                [copied (array-ref present bss)]
                [(= sym.section graph.absolute) 65521]
                [else
                  (array-ref
                    present
                    (output-kind (& (array-ref g.sections.slots sym.section))))])]
            ;; An STT_TLS definition's value is its offset in the template.
            [value : i64
              (cond
                [(and row.defined (= (bit-and row.info 15) 6))
                  (- (address-of g s (& l) symbol) l.tls.start)]
                [row.defined (vaddr (& l) (address-of g s (& l) symbol))]
                [(and
                    (bind.canonical-plt? p symbol)
                    (>= (array-ref s.plt symbol) 0))
                  (vaddr (& l) (plt-address (& l) (array-ref s.plt symbol)))]
                [else 0])]
            [entry : dynamic.DynamicSymbol
              (dynamic.DynamicSymbol
                (array-ref table.names (+ (+ 2 needed) i)).offset
                row.info
                row.other
                section
                (cast value : u64)
                (cast row.size : u64))]
            (set! (array-ref symbols (array-ref index i)) entry)
            (set!
              (array-ref image-symbols (array-ref index i))
              (ImageSymbol (dynamic-name row) entry row.version))))
        (set!
          (array-ref symbols 0)
          (dynamic.DynamicSymbol 0 0 0 0 (cast 0 : u64) (cast 0 : u64)))
        (set!
          (array-ref image-symbols 0)
          (ImageSymbol
            ""
            (dynamic.DynamicSymbol 0 0 0 0 (cast 0 : u64) (cast 0 : u64))
            0))
        (let
          [check : dynamic.DynamicCheck
            (dynamic.new-check (& (dynamic.default-limits)))]
          [dynsym-bytes : (__tl_dyn-array u8)
            (dynamic.encode-dynsym (& symbols) (&mut check))]
          (unless check.ok (return (Err (codec-error (& check)))))
          (finish!
            g
            p
            s
            (& l)
            (& dynsym-index)
            (& dynsym-bytes)
            image-symbols
            table
            loader-table
            selection
            plan
            executable
            entry
            hash
            version-bytes
            verneed-count
            (& present)
            undefined))))))

;; The static writer's plan of the ranges its backtrace and DWARF passes
;; read: the backtrace strings. Both resolve addresses at the static image
;; base, which only an ET_EXEC shares (a PIE or DSO has neither table).
(define (static-plan [l : (& Layout)]) : layout.Plan
  (let
    [p : layout.Plan
      (layout.Plan
        (make-array layout.Range 12)
        (make-array layout.Range 3)
        0
        0
        (__tl_make-array layout.DebugSection 0))]
    (set! (array-ref p.ranges input.backtrace-strings) (array-ref l.tables 1))
    p))

(defenum DebugResult
  (Ok (__tl_dyn-array layout.DebugSection))
  (Err String))

;; The inputs' TypeLisp DWARF, which the driver keeps only on request,
;; relocated by the static writer's pass; in a PIE or DSO it stays unwritten.
(define (debug-sections! [g : (&mut r graph.Graph)] [l : (& Layout)]) : DebugResult
  (if (= l.base layout.image-base)
    (let
      [p : layout.Plan (static-plan l)]
      (match (dwarf.prepare! g (&mut p))
        [(Ok) (Ok p.debug)]
        [(Err why) (Err why)]))
    (Ok (__tl_make-array layout.DebugSection 0))))

(define (by-symbol [s : (& Slots)] [symbol : i64]) : i64
  (array-ref s.row symbol))

;; The TLS GOT words: an initial-exec word holds the thread-pointer offset
;; (R_X86_64_TPOFF64), a general-dynamic pair the module and the offset in its
;; block (DTPMOD64, DTPOFF64; the offset written in place for a locally bound
;; symbol), and the local-dynamic pair this module (DTPMOD64) and 0.
(define (tls-slots!
  [out : (&mut (__tl_dyn-array u8))]
  [rows : (&mut reloc_vec.Vec)]
  [g : (& r graph.Graph)]
  [p : (& r bind.Plan)]
  [s : (& Slots)]
  [l : (& Layout)]
  [dynsym-index : (& (__tl_dyn-array i64))]) : graph.Status
  (for [target (iterator.range 0 g.symbols.len)]
    (let
      [ie : i64 (array-ref s.tls-ie target)]
      [gd : i64 (array-ref s.tls-gd target)]
      ;; References share their canonical target's binding flags, but only
      ;; the target owns slots and a possible .dynsym row.
      (when (and (< ie 0) (< gd 0)) (continue))
      (let
        [dynamic : bool (bind.dynsym? p target)]
        [symbol : i64
          (if dynamic
            (array-ref dynsym-index (by-symbol s target))
            0)]
        [offset : i64
          (if dynamic
            0
            (- (address-of g s l target) l.tls.start))]
        (when
          (>= ie 0)
          (reloc_vec.push-ref!
            rows
            (DynamicRelocation (tls-got-address l s ie) r-tpoff64 symbol offset)))
        (when
          (>= gd 0)
          (reloc_vec.push-ref!
            rows
            (DynamicRelocation (tls-got-address l s gd) r-dtpmod64 symbol 0))
          (if dynamic
            (reloc_vec.push-ref!
              rows
              (DynamicRelocation
                (tls-got-address l s (+ gd 1))
                r-dtpoff64
                symbol
                0))
            (le.set-u64! out (tls-got-address l s (+ gd 1)) offset))))))
  (when
    (>= s.tls-ld 0)
    (reloc_vec.push-ref!
      rows
      (DynamicRelocation (tls-got-address l s s.tls-ld) r-dtpmod64 0 0)))
  (Ok))

(define (finish!
  [g : (&mut r graph.Graph)]
  [p : (& r bind.Plan)]
  [s : (& Slots)]
  [l : (& Layout)]
  [dynsym-index : (& (__tl_dyn-array i64))]
  [dynsym-bytes : (& (__tl_dyn-array u8))]
  [image-symbols : (__tl_dyn-array ImageSymbol)]
  [table : (& dynamic.Dynstr)]
  [loader-table : (& loader.LoaderTable)]
  [selection : (& r select.DsoSelection)]
  [plan : (& loader.LoaderPlan)]
  [executable : bool]
  [entry : i64]
  [hash : (& (__tl_dyn-array u8))]
  [version-bytes : (& versions.VersionBytes)]
  [verneed-count : i64]
  [present : (& (__tl_dyn-array i64))]
  [undefined : i64]) : ImageResult
  (let
    [needed : i64 selection.needed.len]
    [names-table : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [headers : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [debug : (__tl_dyn-array layout.DebugSection)
      (match (debug-sections! g l)
        [(Ok sections) sections]
        [(Err why) (return (fail why))])]
    [sections : (__tl_dyn-array ImageSection)
      (__tl_make-array ImageSection (+ section-kinds (array-length debug)))]
    [shown : i64 0]
    [debug-end : i64 l.file-end]
    (buf.byte-buf-builder-push (&mut names-table) (cast 0 : u8))
    (for [kind (iterator.range 0 section-kinds)]
      (when
        (> (array-ref present kind) 0)
        (let
          [r : layout.Range (array-ref l.ranges kind)]
          [link : i64
            (cond
              [(or
                  (= kind gnu-hash)
                  (= kind versym)
                  (= kind rela-dyn)
                  (= kind rela-plt))
                (array-ref present dynsym)]
              [(or (= kind dynsym) (= kind verneed) (= kind dynamic-section))
                (array-ref present dynstr)]
              [else 0])]
          [info : i64
            (cond
              [(= kind dynsym) undefined]
              [(= kind verneed) verneed-count]
              [(= kind rela-plt) (array-ref present got-plt)]
              [else 0])]
          (set!
            (array-ref sections shown)
            (ImageSection
              (section-name kind)
              (section-type kind)
              (section-flags kind)
              (vaddr l r.start)
              r.start
              (- r.end r.start)
              link
              info
              (if (> r.alignment 0)
                r.alignment
                1)
              (entry-size kind)))
          (+= shown 1))))
    ;; The DWARF sections follow the loaded bytes, before .shstrtab.
    (for [i (iterator.range 0 (array-length debug))]
      (let
        [part : (& debug layout.DebugSection) (& (array-ref debug i))]
        [n : i64 (array-length part.bytes)]
        (set!
          (array-ref sections shown)
          (ImageSection
            (dwarf_profile.name part.slot)
            1
            0
            0
            debug-end
            n
            0
            0
            1
            0))
        (+= shown 1)
        (+= debug-end n)))
    (let
      [shstrtab : i64 (+ shown 1)]
      [name-offsets : (__tl_dyn-array i64) (__tl_make-array i64 (+ shown 1))]
      (for [i (iterator.range 0 shown)]
        (set! (array-ref name-offsets i) names-table.len)
        (object_elf.compiler-object-elf-push-shstrtab-name!
          (&mut names-table)
          (& (array-ref sections i).name)))
      (set! (array-ref name-offsets shown) names-table.len)
      (object_elf.compiler-object-elf-push-shstrtab-name!
        (&mut names-table)
        ".shstrtab")
      (let
        [names-at : i64 debug-end]
        [sh-at : i64 (align (+ debug-end names-table.len) 8)]
        [total : i64 (+ sh-at (* (+ shown 2) 64))]
        [out : (__tl_dyn-array u8) (__tl_make-array u8 total)]
        [relocations : reloc_vec.Vec (reloc_vec.new)]
        [symbolic : reloc_vec.Vec (reloc_vec.new)]
        [plt-rows : reloc_vec.Vec (reloc_vec.new)]
        [segments : (__tl_dyn-array ImageSegment) (segments-of plan l)]
        (when
          (> total layout.max-image)
          (return (fail "dynamic image exceeds layout limit")))
        ;; ELF header: ELFCLASS64, little endian, ET_EXEC or ET_DYN for x86-64.
        (le.set-u32! (&mut out) 0 1179403647)
        (set! (array-ref out 4) (cast 2 : u8))
        (set! (array-ref out 5) (cast 1 : u8))
        (set! (array-ref out 6) (cast 1 : u8))
        (le.set-u16!
          (&mut out)
          16
          (match (& plan.output)
            [(bind.DynamicExec) 2]
            [_ 3]))
        (le.set-u16! (&mut out) 18 62)
        (le.set-u32! (&mut out) 20 1)
        (le.set-u64! (&mut out) 24 (vaddr l entry))
        (le.set-u64! (&mut out) 32 64)
        (le.set-u64! (&mut out) 40 sh-at)
        (le.set-u16! (&mut out) 52 64)
        (le.set-u16! (&mut out) 54 56)
        (le.set-u16! (&mut out) 56 (array-length segments))
        (le.set-u16! (&mut out) 58 64)
        (le.set-u16! (&mut out) 60 (+ shown 2))
        (le.set-u16! (&mut out) 62 shstrtab)
        (for [i (iterator.range 0 (array-length segments))]
          (phdr! (&mut out) i (& (array-ref segments i))))
        (when
          executable
          (for [i
            (iterator.range 0 (string.string-length (& plan.interpreter)))]
            (set!
              (array-ref out (+ (array-ref l.ranges interp).start i))
              (cast (string.char-at (& plan.interpreter) i) : u8))))
        (copy-bytes! (&mut out) (array-ref l.ranges gnu-hash).start hash)
        (copy-bytes! (&mut out) (array-ref l.ranges dynsym).start dynsym-bytes)
        (copy-bytes!
          (&mut out)
          (array-ref l.ranges dynstr).start
          (& table.bytes))
        (copy-bytes!
          (&mut out)
          (array-ref l.ranges versym).start
          (& version-bytes.symbols))
        (copy-bytes!
          (&mut out)
          (array-ref l.ranges verneed).start
          (& version-bytes.needs))
        ;; Input sections and their edges.
        (for [i (iterator.range 0 g.sections.len)]
          (let
            [section : (& r graph.LinkSection)
              (& (array-ref g.sections.slots i))]
            (when
              (and
                (graph.section-live? g section)
                (copied-class? section.class))
              (when
                (> (array-length section.bytes) 0)
                (for [j (iterator.range 0 section.size)]
                  (set!
                    (array-ref out (+ section.offset j))
                    (array-ref section.bytes j))))
              (let
                [e : i64
                  (if (patched-class? section.class)
                    section.first-edge
                    -1)]
                (while (>= e 0)
                  (match (patch!
                    (&mut out)
                    (&mut relocations)
                    (&mut symbolic)
                    g
                    p
                    s
                    l
                    dynsym-index
                    section
                    e)
                    [(Ok) unit]
                    [(Err why) (return (Err why))])
                  (set! e (array-ref g.edges.slots e).next))))))
        ;; The backtrace map's code and string addresses, at the ET_EXEC base,
        ;; and the DWARF bytes.
        (backtrace.relocate! (&mut out) g (& (static-plan l)))
        (let
          [at : i64 l.file-end]
          (for [i (iterator.range 0 (array-length debug))]
            (copy-bytes! (&mut out) at (& (array-ref debug i).bytes))
            (+= at (array-length (array-ref debug i).bytes))))
        ;; GOT slots: GLOB_DAT for dynamic symbols, RELATIVE for local ones,
        ;; the value itself for absolute ones and 0 for undefined ones.
        (for [i (iterator.range 0 s.got-symbols.len)]
          (let
            [target : i64 (array-ref s.got-symbols.slots i)]
            [at : i64 (got-address l i)]
            [value : i64 (address-of g s l target)]
            (cond
              [(bind.dynsym? p target)
                (reloc_vec.push-ref!
                  (&mut symbolic)
                  (DynamicRelocation
                    at
                    r-glob-dat
                    (array-ref dynsym-index (by-symbol s target))
                    0))]
              [(got-relative? g p target)
                (le.set-u64! (&mut out) at (vaddr l value))
                (reloc_vec.push-ref!
                  (&mut relocations)
                  (DynamicRelocation at r-relative 0 value))]
              [else (le.set-u64! (&mut out) at (symbol-vaddr g s l target))])))
        ;; Copy relocations.
        (for [i (iterator.range 0 (array-length p.dynsym))]
          (let
            [symbol : i64 (array-ref p.dynsym i)]
            (when
              (and (bind.copied? p symbol) (bind.copy-names-symbol? p symbol))
              (reloc_vec.push-ref!
                (&mut symbolic)
                (DynamicRelocation
                  (address-of g s l symbol)
                  r-copy
                  (array-ref dynsym-index (+ i 1))
                  0)))))
        (for [i (iterator.range 0 p.aliases.len)]
          (let
            [a : (& r bind.CopyAlias) (& (array-ref p.aliases.slots i))]
            (when
              a.relocated
              (reloc_vec.push-ref!
                (&mut symbolic)
                (DynamicRelocation
                  (address-of g s l a.symbol)
                  r-copy
                  (array-ref dynsym-index (+ (+ (array-length p.dynsym) i) 1))
                  0)))))
        ;; TLS GOT words, after the ordinary slots, with their rows after the
        ;; other symbolic rows.
        (try (tls-slots! (&mut out) (&mut symbolic) g p s l dynsym-index))
        ;; PLT, .got.plt and JUMP_SLOT rows.
        (when
          (> s.plt-symbols.len 0)
          (copy-bytes!
            (&mut out)
            (array-ref l.ranges plt).start
            (& (plt-bytes l s.plt-symbols.len)))
          (le.set-u64!
            (&mut out)
            (array-ref l.ranges got-plt).start
            (vaddr l (array-ref l.ranges dynamic-section).start))
          (for [i (iterator.range 0 s.plt-symbols.len)]
            (le.set-u64!
              (&mut out)
              (got-plt-address l i)
              (vaddr l (+ (plt-address l i) 6)))
            (reloc_vec.push-ref!
              (&mut plt-rows)
              (DynamicRelocation
                (got-plt-address l i)
                r-jump-slot
                (array-ref
                  dynsym-index
                  (by-symbol s (array-ref s.plt-symbols.slots i)))
                0))))
        (for [i (iterator.range 0 symbolic.len)]
          (reloc_vec.push-ref! (&mut relocations) (array-ref symbolic.slots i)))
        ;; RELATIVE rows first by offset, every other row in emission order.
        (let
          [order : i64_vec.Vec (i64_vec.new)]
          [sorted : reloc_vec.Vec (reloc_vec.new)]
          (for [i (iterator.range 0 relocations.len)]
            (i64_vec.push-ref!
              (&mut order)
              (relaxation.order-key
                (array-ref relocations.slots i).kind
                (array-ref relocations.slots i).offset
                i)))
          (relaxation.order! (&mut order))
          (for [i (iterator.range 0 order.len)]
            (reloc_vec.push-ref!
              (&mut sorted)
              (array-ref
                relocations.slots
                (relaxation.order-index (array-ref order.slots i)))))
          (set! relocations (relocated l (& sorted)))
          (set! plt-rows (relocated l (& plt-rows))))
        ;; The rows written fill exactly the .rela.dyn the slot plan sized.
        (unless
          (= (* relocations.len 24) (range-size l rela-dyn))
          (return
            (fail
              "dynamic relocations disagree with the planned .rela.dyn size")))
        (copy-bytes!
          (&mut out)
          (array-ref l.ranges rela-dyn).start
          (& (rela-bytes (& relocations))))
        (copy-bytes!
          (&mut out)
          (array-ref l.ranges rela-plt).start
          (& (rela-bytes (& plt-rows))))
        ;; .dynamic: DT_NEEDED, the loader rows, then the tables.
        (let
          [limit : i64 (- (/ (range-size l dynamic-section) 16) 1)]
          [rows : (__tl_dyn-array dynamic.DynamicEntry)
            (__tl_make-array dynamic.DynamicEntry limit)]
          [n : i64 0]
          [check : dynamic.DynamicCheck
            (dynamic.new-check (& (dynamic.default-limits)))]
          (for [k (iterator.range 0 needed)]
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-needed
              (array-ref table.names (+ 2 k)).offset))
          ;; A shared object with initial-exec TLS access says DF_STATIC_TLS.
          (let
            [static-tls : bool
              (and
                (not executable)
                (any? [i (iterator.range 0 (array-length s.tls-ie))]
                  (>= (array-ref s.tls-ie i) 0)))]
            [flagged : bool false]
            (for [i (iterator.range 0 (array-length loader-table.entries))]
              (let
                [entry : dynamic.DynamicEntry
                  (array-ref loader-table.entries i)]
                (if (and static-tls (= entry.tag dynamic.dt-flags))
                  (begin
                    (set!
                      (array-ref rows n)
                      (dynamic.DynamicEntry
                        entry.tag
                        (bit-or entry.value dynamic.df-static-tls)))
                    (set! flagged true))
                  (set! (array-ref rows n) entry))
                (+= n 1)))
            (when
              (and static-tls (not flagged))
              (dynamic-row
                (&mut rows)
                (&mut n)
                dynamic.dt-flags
                (cast dynamic.df-static-tls : i64))))
          (for [k (iterator.range 0 2)]
            (let
              [at : i64
                (code-address
                  g
                  (if (= k 0)
                    "_init"
                    "_fini"))]
              (when
                (>= at 0)
                (dynamic-row
                  (&mut rows)
                  (&mut n)
                  (if (= k 0)
                    dynamic.dt-init
                    dynamic.dt-fini)
                  at))))
          (for [kind (iterator.range 0 3)]
            (let
              [r : layout.Range (array-ref l.arrays kind)]
              (when
                (and (> r.end r.start) (or executable (> kind 0)))
                (dynamic-row
                  (&mut rows)
                  (&mut n)
                  (match kind
                    [0 dynamic.dt-preinit-array]
                    [1 dynamic.dt-init-array]
                    [_ dynamic.dt-fini-array])
                  r.start)
                (dynamic-row
                  (&mut rows)
                  (&mut n)
                  (match kind
                    [0 dynamic.dt-preinit-arraysz]
                    [1 dynamic.dt-init-arraysz]
                    [_ dynamic.dt-fini-arraysz])
                  (- r.end r.start)))))
          (dynamic-row
            (&mut rows)
            (&mut n)
            dynamic.dt-gnu-hash
            (array-ref l.ranges gnu-hash).start)
          (dynamic-row
            (&mut rows)
            (&mut n)
            dynamic.dt-strtab
            (array-ref l.ranges dynstr).start)
          (dynamic-row
            (&mut rows)
            (&mut n)
            dynamic.dt-symtab
            (array-ref l.ranges dynsym).start)
          (dynamic-row
            (&mut rows)
            (&mut n)
            dynamic.dt-strsz
            (range-size l dynstr))
          (dynamic-row (&mut rows) (&mut n) dynamic.dt-syment 24)
          (when
            (> s.plt-symbols.len 0)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-pltgot
              (array-ref l.ranges got-plt).start)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-pltrelsz
              (range-size l rela-plt))
            (dynamic-row (&mut rows) (&mut n) dynamic.dt-pltrel dynamic.dt-rela)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-jmprel
              (array-ref l.ranges rela-plt).start))
          (when
            (> relocations.len 0)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-rela
              (array-ref l.ranges rela-dyn).start)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-relasz
              (range-size l rela-dyn))
            (dynamic-row (&mut rows) (&mut n) dynamic.dt-relaent 24)
            (let
              [count : i64 0]
              (while (and
                (< count relocations.len)
                (= (array-ref relocations.slots count).kind r-relative))
                (+= count 1))
              (when
                (> count 0)
                (dynamic-row (&mut rows) (&mut n) dynamic.dt-relacount count))))
          (when
            (> verneed-count 0)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-verneed
              (array-ref l.ranges verneed).start)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-verneednum
              verneed-count)
            (dynamic-row
              (&mut rows)
              (&mut n)
              dynamic.dt-versym
              (array-ref l.ranges versym).start))
          (let
            [entries : (__tl_dyn-array dynamic.DynamicEntry)
              (__tl_make-array dynamic.DynamicEntry n)]
            (for [i (iterator.range 0 n)]
              (let
                [row : dynamic.DynamicEntry (array-ref rows i)]
                (set!
                  (array-ref entries i)
                  (if (address-tag? row.tag)
                    (dynamic.DynamicEntry
                      row.tag
                      (cast (vaddr l (cast row.value : i64)) : u64))
                    row))))
            (let
              [dynamic-bytes : (__tl_dyn-array u8)
                (dynamic.encode-dynamic (& entries) (&mut check))]
              (unless check.ok (return (Err (codec-error (& check)))))
              (copy-bytes!
                (&mut out)
                (array-ref l.ranges dynamic-section).start
                (& dynamic-bytes))
              ;; .shstrtab and the section headers.
              (obj.compiler-object-layout-copy-bytes!
                (&mut out)
                names-at
                (& names-table.slots)
                0
                names-table.len)
              (obj-headers!
                (&mut headers)
                (& sections)
                shown
                (& name-offsets)
                names-at
                names-table.len)
              (obj.compiler-object-layout-copy-bytes!
                (&mut out)
                sh-at
                (& headers.slots)
                0
                headers.len)
              (Ok
                (DynamicImage
                  (output-of (& plan.output))
                  (vaddr l entry)
                  (string.copy (& plan.interpreter))
                  (needed-names selection)
                  (shown-sections (& sections) shown names-at names-table.len)
                  segments
                  entries
                  image-symbols
                  (rows-array (& relocations))
                  (rows-array (& plt-rows))
                  out)))))))))

(define (needed-names [selection : (& r select.DsoSelection)]) : (__tl_dyn-array
    String)
  (let
    [out : (__tl_dyn-array String)
      (__tl_make-array String selection.needed.len)]
    (for [k (iterator.range 0 selection.needed.len)]
      (set!
        (array-ref out k)
        (string.copy (& (array-ref selection.needed.slots k).name))))
    out))

;; The emitted section table: the null row, the present sections, then
;; .shstrtab.
(define (shown-sections
  [sections : (& r (__tl_dyn-array ImageSection))]
  [shown : i64]
  [names-at : i64]
  [names-size : i64]) : (__tl_dyn-array ImageSection)
  (let
    [out : (__tl_dyn-array ImageSection)
      (__tl_make-array ImageSection (+ shown 2))]
    (set! (array-ref out 0) (ImageSection "" 0 0 0 0 0 0 0 0 0))
    (for [i (iterator.range 0 shown)]
      (let
        [r : (& r ImageSection) (& (array-ref sections i))]
        (set!
          (array-ref out (+ i 1))
          (ImageSection
            (string.copy (& r.name))
            r.kind
            r.flags
            r.address
            r.offset
            r.size
            r.link
            r.info
            r.alignment
            r.entry-size))))
    (set!
      (array-ref out (+ shown 1))
      (ImageSection ".shstrtab" 3 0 0 names-at names-size 0 0 1 0))
    out))

(define (obj-headers!
  [out : (&mut buf.ByteBufBuilder)]
  [sections : (& r (__tl_dyn-array ImageSection))]
  [shown : i64]
  [names : (& (__tl_dyn-array i64))]
  [names-at : i64]
  [names-size : i64]) : unit
  (object_elf.compiler-object-elf-push-section-header! out 0 0 0 0 0 0 0 0 0 0)
  (for [i (iterator.range 0 shown)]
    (let
      [r : (& r ImageSection) (& (array-ref sections i))]
      (object_elf.compiler-object-elf-push-section-header!
        out
        (array-ref names i)
        r.kind
        r.flags
        r.address
        r.offset
        r.size
        r.link
        r.info
        r.alignment
        r.entry-size)))
  (object_elf.compiler-object-elf-push-section-header!
    out
    (array-ref names shown)
    3
    0
    0
    names-at
    names-size
    0
    0
    1
    0))