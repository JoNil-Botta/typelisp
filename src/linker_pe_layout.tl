(import compiler_runtime_bindings as runtime)
(import linker_static_graph as graph)
(import linker_pe_input as input)
(import linker_pe_imports as imp)
(import linker_pe_base_reloc as reloc)
(import linker_pe_exports as ex)
(import stdlib.byte_le as le)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.sort)

;; An AMD64 console image. Its rebasing profile (`reloc.Rebase`) decides the
;; base relocation section and the matching header characteristics; the EXE
;; profile still follows the driver's /DYNAMICBASE:NO ABI. Each class has one
;; output section. Contributions retain their graph identity.
(define base-va : i64
  0x140000000)
(define pe : i64
  64)
(define optional : i64
  88)
(define table : i64
  328)
(define class-count : i64
  11)
(define section-names : (Array String 12)
  (array
    ""
    ".text"
    ".rdata"
    ".data"
    ".bss"
    ".pdata"
    ".xdata"
    ".rsrc"
    ".tls"
    ".CRT"
    ".idata"
    ".reloc"))
(define permissions : (Array i64 12)
  (array
    0
    0x60000020
    0x40000040
    0xc0000040
    0xc0000080
    0x40000040
    0x40000040
    0x40000040
    0xc0000040
    0x40000040
    0xc0000040
    0x42000040))

(defstruct Span
  (size i64)
  (rva i64)
  (file i64)
  (raw-size i64)
  (number i64)
  (alignment i64))

(defstruct Plan
  (sections (Array Span 12))
  (count i64)
  (headers i64)
  (size i64)
  (file-size i64))

;; `end` is the RVA EndAddressOfRawData names.
(defstruct TlsClaim
  (address i64)
  (index i64)
  (alignment i64)
  (first-callback i64)
  (end i64))

(define (spans) : (Array Span 12)
  (make-array Span 12))

(define (empty-plan) : Plan
  (Plan (spans) 0 0 4096 0))

(defenum ResultPlan
  (Ok Plan)
  (Err String))

(define (order [g : (& g graph.Graph)]) : (__tl_dyn-array i64)
  (let
    [n g.sections.len]
    [rows (__tl_make-array i64 n)]
    [scratch (__tl_make-array i64 n)]
    [width : i64 1]
    (for [i (iterator.range 0 n)]
      (set! (array-ref rows i) i))
    (while (< width n)
      (let
        [a : i64 0]
        (while (< a n)
          (let
            [mid
              (if (< (+ a width) n)
                (+ a width)
                n)]
            [end
              (if (< (+ mid width) n)
                (+ mid width)
                n)]
            [left a]
            [right mid]
            (for [i (iterator.range a end)]
              (if (and
                (< right end)
                (or
                  (= left mid)
                  (sort.string-less-borrowed?
                    (& (array-ref g.sections.slots (array-ref rows right)).name)
                    (& (array-ref g.sections.slots (array-ref rows left)).name))))
                (begin
                  (set! (array-ref scratch i) (array-ref rows right))
                  (+= right 1))
                (begin
                  (set! (array-ref scratch i) (array-ref rows left))
                  (+= left 1))))
            (set! a end)))
        (set! scratch (replace! rows scratch))
        (set! width (* 2 width))))
    rows))

;; `reloc?` reserves the `.reloc` section header before any file offset is
;; fixed; `place-reloc!` sizes it once relocation has registered every site.
(define (plan! [g : (&mut g graph.Graph)] [reloc? : bool]) : ResultPlan
  (let
    [p (empty-plan)]
    [rows (order g)]
    (for [i (iterator.range 0 g.sections.len)]
      (let
        [live (graph.live? g (array-ref rows i))]
        [s : (&mut g graph.LinkSection)
          (&mut (array-ref g.sections.slots (array-ref rows i)))]
        (when
          live
          (unless
            (and (> s.class 0) (< s.class input.reloc))
            (return (Err "invalid live section class")))
          (let
            [r : (&mut p Span) (&mut (array-ref p.sections s.class))]
            (when
              (and (= s.class input.resource) (> r.size 0) (> s.size 0))
              (return (Err "multiple manifest resource trees")))
            (when
              (and (= s.class input.pdata) (!= (% s.size 12) 0))
              (return (Err "partial runtime function")))
            (set!
              s.offset
              (imp.align
                r.size
                (if (= s.class input.pdata)
                  4
                  s.alignment)))
            (set! r.size (+ s.offset s.size))
            (when (> s.alignment r.alignment) (set! r.alignment s.alignment))
            (when
              (> r.size input.max-bytes)
              (return (Err "PE section exceeds size limit")))))))
    (for [c (iterator.range 1 (+ class-count 1))]
      (when (> (array-ref p.sections c).size 0) (+= p.count 1)))
    (when reloc? (+= p.count 1))
    (set! p.headers (imp.align (+ table (* p.count 40)) 512))
    (set! p.file-size p.headers)
    (let
      [number : i64 0]
      (for [c (iterator.range 1 (+ class-count 1))]
        (let
          [r : (&mut p Span) (&mut (array-ref p.sections c))]
          (when
            (> r.size 0)
            (+= number 1)
            (set! r.number number)
            (set! r.rva p.size)
            (set! p.size (+ p.size (imp.align r.size 4096)))
            (unless
              (= c input.bss)
              (set! r.file p.file-size)
              (set! r.raw-size (imp.align r.size 512))
              (+= p.file-size r.raw-size))))))
    (when
      (> p.size input.max-bytes)
      (return (Err "PE image exceeds size limit")))
    (Ok p)))

;; The `.reloc` section follows every other section, so its blocks move no
;; contribution.
(define (place-reloc! [p : (&mut p Plan)] [reserved? : bool] [size : i64]) : graph.Status
  (unless
    (= reserved? (> size 0))
    (return (Err "base relocation section changed after layout")))
  (when
    (> size 0)
    (let
      [r : (&mut p Span) (&mut (array-ref p.sections input.reloc))]
      (set! r.size size)
      (set! r.rva p.size)
      (set! r.file p.file-size)
      (set! r.raw-size (imp.align size 512))
      (set! r.number p.count)
      (set! r.alignment 4)
      (+= p.size (imp.align size 4096))
      (+= p.file-size r.raw-size))
    (when
      (> p.size input.max-bytes)
      (return (Err "PE image exceeds size limit"))))
  (Ok))

;; An ADDR64 to a section-relative target holds a virtual address the loader
;; adjusts when it rebases the image; one to an absolute symbol does not.
(define (rebased-sites? [g : (& g graph.Graph)]) : bool
  (for [i (iterator.range 1 g.sections.len)]
    (let
      [edge
        (if (graph.section-live? g (& (array-ref g.sections.slots i)))
          (array-ref g.sections.slots i).first-edge
          -1)]
      (while (>= edge 0)
        (let
          [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
          [id (graph.winner g e.symbol)]
          (when
            (and
              (= e.kind 1)
              (>= id 0)
              (!= (array-ref g.symbols.slots id).section graph.absolute))
            (return true))
          (set! edge e.next)))))
  false)

;; Mapped initialized bytes a base relocation may patch: every present section
;; except `.bss`, the sorted `.pdata` and `.reloc` itself.
(define (patchable? [sections : (& (Array Span 12))] [c : i64]) : bool
  (and
    (> (array-ref (deref sections) c).size 0)
    (!= c input.bss)
    (!= c input.pdata)
    (!= c input.reloc)))

(define (extents [sections : (& s (Array Span 12))]) : (__tl_dyn-array
    reloc.Extent)
  (let
    [count : i64 0]
    (for [c (iterator.range 1 (+ class-count 1))]
      (when (patchable? sections c) (+= count 1)))
    (let
      [out (__tl_make-array reloc.Extent count)]
      [next : i64 0]
      (for [c (iterator.range 1 (+ class-count 1))]
        (when
          (patchable? sections c)
          (set!
            (array-ref out next)
            (reloc.Extent
              (array-ref (deref sections) c).rva
              (array-ref (deref sections) c).size))
          (+= next 1)))
      out)))

(define (rva [g : (& g graph.Graph)] [p : (& Plan)] [id : i64]) : i64
  (let
    [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots id))]
    [s : (& g graph.LinkSection) (& (array-ref g.sections.slots sym.section))]
    (+ (array-ref p.sections s.class).rva s.offset sym.value)))

;; A synthetic contribution's final RVA. Two-phase producers reserve a
;; bounded contribution before layout and render after it from this address.
(define (contribution-rva
  [g : (& g graph.Graph)]
  [p : (& Plan)]
  [section : i64]) : i64
  (let
    [s : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
    (+ (array-ref p.sections s.class).rva s.offset)))

;; Each class's output section RVA, by class.
(define (class-rvas [p : (& Plan)]) : (__tl_dyn-array i64)
  (let
    [out (__tl_make-array i64 (+ class-count 1))]
    (for [c (iterator.range 1 (+ class-count 1))]
      (set! (array-ref out c) (array-ref p.sections c).rva))
    out))

(define (relocate!
  [g : (&mut g graph.Graph)]
  [p : (& Plan)]
  [sites : (&mut reloc.Registry)]) : graph.Status
  (for [i (iterator.range 1 g.sections.len)]
    (let
      [s : (& g graph.LinkSection) (& (array-ref g.sections.slots i))]
      [source
        (+
          (if (graph.section-live? g s)
            (array-ref p.sections s.class).rva
            0)
          s.offset)]
      [edge
        (if (graph.section-live? g s)
          s.first-edge
          -1)]
      (while (>= edge 0)
        (let
          [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
          [id (graph.winner g e.symbol)]
          [k e.kind]
          [at e.offset]
          [v : i64 0]
          (when (< id 0) (return (Err "unresolved relocation")))
          (let
            [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots id))]
            [absolute? (= sym.section graph.absolute)]
            [c : i64 0]
            (unless
              absolute?
              (when
                (or (< sym.section 0) (not (graph.live? g sym.section)))
                (return (Err "relocation to unselected section")))
              (set! c (array-ref g.sections.slots sym.section).class)
              (when
                (and (= c input.pdata) (!= k 10))
                (return (Err "address relocation into sorted .pdata"))))
            (set!
              v
              (if absolute?
                sym.value
                (rva g p id)))
            (let
              [out : (&mut g (__tl_dyn-array u8))
                (&mut (array-ref g.sections.slots i).bytes)]
              (cond
                [(= k 1)
                  (let
                    [add (le.read-u64 out at)]
                    [va
                      (+
                        v
                        (if absolute?
                          0
                          base-va))]
                    (when
                      (or (> add (- 9223372036854775807 va)) (< add (- 0 va)))
                      (return (Err "ADDR64 overflow")))
                    (unless
                      absolute?
                      (reloc.register!
                        sites
                        (reloc.Site (+ source at) reloc.dir64 8 i -1)))
                    (le.set-u64! out at (+ va add)))]
                [(= k 10)
                  (let
                    [num
                      (+ (le.read-u16 out at) (array-ref p.sections c).number)]
                    (when
                      (or absolute? (> num 65535))
                      (return (Err "invalid SECTION relocation")))
                    (le.set-u16! out at num))]
                [else
                  (let
                    [add (cast (cast (le.read-u32 out at) : i32) : i64)]
                    (cond
                      [(= k 2) (unless absolute? (+= v base-va))]
                      [(= k 3)
                        (when
                          absolute?
                          (return (Err "absolute ADDR32NB target")))]
                      [(and (>= k 4) (<= k 9))
                        (when absolute? (return (Err "absolute REL32 target")))
                        (set! v (- v (+ source at k)))]
                      [(= k 11)
                        (when absolute? (return (Err "absolute SECREL target")))
                        (set! v (- v (array-ref p.sections c).rva))]
                      [else (return (Err "unsupported AMD64 relocation"))])
                    (+= v add)
                    (unless
                      (if (and (>= k 4) (<= k 9))
                        (and (>= v -2147483648) (<= v 2147483647))
                        (and (>= v 0) (<= v 4294967295)))
                      (return (Err "AMD64 relocation overflow")))
                    (le.set-u32! out at v))])))
          (set! edge e.next)))))
  (Ok))

;; Data-directory slots. Each has one owner, which claims it once after
;; layout with its final RVA and size; an unclaimed slot stays (0, 0). An
;; empty table claims (0, 0) and so still has its single owner.
(define export-slot : i64
  0)
(define import-slot : i64
  1)
(define resource-slot : i64
  2)
(define exception-slot : i64
  3)
(define debug-slot : i64
  6)
(define tls-slot : i64
  9)
(define load-config-slot : i64
  10)
(define iat-slot : i64
  12)

(defstruct Directories
  (rva (Array i64 16))
  (size (Array i64 16))
  (claimed (Array bool 16)))

(define (directories) : Directories
  (Directories (make-array i64 16) (make-array i64 16) (make-array bool 16)))

(define (claim! [d : (&mut Directories)] [slot : i64] [rva : i64] [size : i64]) : graph.Status
  (unless
    (and (>= slot 0) (< slot 16))
    (return (Err (format.format "unknown PE data directory {}" slot))))
  (when
    (array-ref d.claimed slot)
    (return (Err (format.format "PE data directory {} claimed twice" slot))))
  (unless
    (and
      (>= rva 0)
      (>= size 0)
      (<= rva 0xffffffff)
      (<= size 0xffffffff)
      (= (= rva 0) (= size 0)))
    (return
      (Err
        (format.format
          "invalid PE data directory {} claim ({:#x}, {:#x})"
          slot
          rva
          size))))
  (set! (array-ref d.claimed slot) true)
  (set! (array-ref d.rva slot) rva)
  (set! (array-ref d.size slot) size)
  (Ok))

;; A section-class span claims its slot whole, or (0, 0) when absent.
(define (claim-span!
  [d : (&mut Directories)]
  [slot : i64]
  [p : (& Plan)]
  [class : i64]) : graph.Status
  (claim!
    d
    slot
    (array-ref p.sections class).rva
    (array-ref p.sections class).size))

(define (directory!
  [out : (&mut (__tl_dyn-array u8))]
  [index : i64]
  [address : i64]
  [size : i64]) : unit
  (let
    [at (+ optional 112 (* index 8))]
    (le.set-u32! out at address)
    (le.set-u32! out (+ at 4) size)))

(define (headers!
  [out : (&mut (__tl_dyn-array u8))]
  [p : (& p Plan)]
  [entry : i64]
  [dirs : (& Directories)]
  [rebase : (& reloc.Rebase)]
  [exports : (& ex.ImageExports)]) : unit
  (le.set-u16! out 0 0x5a4d)
  (le.set-u32! out 60 pe)
  (le.set-u32! out pe 0x4550)
  (le.set-u16! out (+ pe 4) 0x8664)
  (le.set-u16! out (+ pe 6) p.count)
  (le.set-u16! out (+ pe 20) 240)
  ;; IMAGE_FILE_DLL marks a DLL link.
  (le.set-u16!
    out
    (+ pe 22)
    (bit-or
      (reloc.file-characteristics rebase)
      (if exports.dll
        0x2000
        0)))
  (le.set-u16! out optional 0x20b)
  (le.set-u32! out (+ optional 4) (array-ref p.sections input.code).raw-size)
  (le.set-u32!
    out
    (+ optional 8)
    (- p.file-size (+ p.headers (array-ref p.sections input.code).raw-size)))
  (le.set-u32! out (+ optional 12) (array-ref p.sections input.bss).size)
  (le.set-u32! out (+ optional 16) entry)
  (le.set-u32! out (+ optional 20) (array-ref p.sections input.code).rva)
  (le.set-u64! out (+ optional 24) base-va)
  (le.set-u32! out (+ optional 32) 4096)
  (le.set-u32! out (+ optional 36) 512)
  (le.set-u16! out (+ optional 40) 6)
  (le.set-u16! out (+ optional 48) 6)
  (le.set-u32! out (+ optional 56) p.size)
  (le.set-u32! out (+ optional 60) p.headers)
  (le.set-u16! out (+ optional 68) 3)
  (le.set-u16! out (+ optional 70) (reloc.dll-characteristics rebase))
  (le.set-u64! out (+ optional 72) runtime.windows-stack-reserve)
  (le.set-u64! out (+ optional 80) 4096)
  (le.set-u64! out (+ optional 88) 1048576)
  (le.set-u64! out (+ optional 96) 4096)
  (le.set-u32! out (+ optional 108) 16)
  (for [c (iterator.range 1 (+ class-count 1))]
    (let
      [r : (& p Span) (& (array-ref p.sections c))]
      (when
        (> r.size 0)
        (let
          [at (+ table (* (- r.number 1) 40))]
          (imp.text! out at (& (array-ref section-names c)))
          (le.set-u32! out (+ at 8) r.size)
          (le.set-u32! out (+ at 12) r.rva)
          (le.set-u32! out (+ at 16) r.raw-size)
          (le.set-u32! out (+ at 20) r.file)
          (le.set-u32! out (+ at 36) (array-ref permissions c))))))
  (for [slot (iterator.range 0 16)]
    (directory! out slot (array-ref dirs.rva slot) (array-ref dirs.size slot))))