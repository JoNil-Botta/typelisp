;; Static TLS over synthetic graphs: a 4-byte template, one callback row and,
;; for the MSVC tlssup convention, a consumed `_tls_used` record. Each case
;; names the defect it plants and the diagnostic that rejects it before any
;; output exists.
(import compiler_runtime_bindings as runtime)
(import linker_gc_core as gc)
(import linker_pe_base_reloc as reloc)
(import linker_pe_imports as imp)
(import linker_pe_input as input)
(import linker_pe_exports as ex)
(import linker_pe_layout as layout)
(import linker_pe_static as linker)
(import linker_pe_verify as verify)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

(define ok : i64
  0)
(define consumed : i64
  1)
(define raw-row : i64
  2)
(define data-row : i64
  3)
(define addend-row : i64
  4)
(define rel32-row : i64
  5)
(define zero-fill : i64
  6)
(define reserved-bits : i64
  7)
(define wrong-index : i64
  8)
(define unrelocated-end : i64
  9)
(define short-record : i64
  10)
(define past-end : i64
  11)
(define duplicate-rows : i64
  12)
(define huge-template : i64
  13)

(define (section!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [class : i64]
  [alignment : i64]
  [size : i64]) : unit
  (graph.add-section!
    g
    (graph.LinkSection
      (string.copy name)
      class
      alignment
      size
      (if (> size 1024)
        (__tl_make-array u8 0)
        (__tl_make-array u8 size))
      -1
      -1
      0)))

(define (symbol!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [offset : i64]
  [global? : bool]) : unit
  (match (imp.symbol! g (string.copy name) section offset global?)
    [(Ok) unit]
    [(Err why) (test.assert-true false why)]))

(define (address!
  [g : (&mut graph.Graph)]
  [section : i64]
  [offset : i64]
  [symbol : i64]
  [kind : i64]) : unit
  (graph.add-edge! g section (graph.LinkEdge symbol offset kind 0 -1)))

;; Sections 1 `.text`, 2 `.tls$B`, 3 `.CRT$XLB`, 4 `.data`; a consumed
;; directory adds 5 `.tls`, 6 `.tls$ZZZ`, 7 `.CRT$XLA`, 8 `.CRT$XLZ`,
;; 9 `.rdata$T` and 10 `.data$T`. Symbols 1 `callback` and 2 `datum`;
;; then 3 `_tls_start`, 4 `_tls_end`, 5 `__xl_a`, 6 `_tls_index`, 7
;; `_tls_used`.
(define (tls-graph [case : i64]) : graph.Graph
  (let
    [g (graph.new)]
    [msvc?
      (and
        (!= case ok)
        (!= case huge-template)
        (!= case duplicate-rows)
        (or (= case consumed) (>= case zero-fill)))]
    (section! (&mut g) "" 0 1 0)
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    (section! (&mut g) ".text" input.code 16 32)
    (section!
      (&mut g)
      ".tls$B"
      input.tls
      4
      (if (= case huge-template)
        (+ input.max-bytes 1)
        4))
    (section!
      (&mut g)
      ".CRT$XLB"
      input.callbacks
      8
      (if (= case duplicate-rows)
        16
        8))
    (section! (&mut g) ".data" input.data 8 8)
    (set! (array-ref (array-ref g.sections.slots 1).bytes 0) 0xc3)
    (set! (array-ref (array-ref g.sections.slots 1).bytes 16) 0xc3)
    (unless
      (= case huge-template)
      (set! (array-ref (array-ref g.sections.slots 2).bytes 0) 17))
    (symbol! (&mut g) (& runtime.windows-process-entry) 1 0 true)
    (symbol! (&mut g) "callback" 1 16 false)
    (symbol! (&mut g) "datum" 4 0 false)
    (cond
      [(= case raw-row)
        (le.set-u64! (&mut (array-ref g.sections.slots 3).bytes) 0 0x140001010)]
      [(= case data-row) (address! (&mut g) 3 0 2 1)]
      [(= case rel32-row) (address! (&mut g) 3 0 1 4)]
      [else
        (address! (&mut g) 3 0 1 1)
        (when (= case duplicate-rows) (address! (&mut g) 3 8 1 1))
        (when
          (= case addend-row)
          (le.set-u64! (&mut (array-ref g.sections.slots 3).bytes) 0 4))])
    (when
      msvc?
      (section! (&mut g) ".tls" input.tls 1 1)
      (section! (&mut g) ".tls$ZZZ" input.tls 1 1)
      (section! (&mut g) ".CRT$XLA" input.callbacks 8 8)
      (section! (&mut g) ".CRT$XLZ" input.callbacks 8 8)
      (section!
        (&mut g)
        ".rdata$T"
        input.rodata
        8
        (if (= case short-record)
          32
          40))
      (section! (&mut g) ".data$T" input.data 4 4)
      (when
        (= case past-end)
        (section! (&mut g) ".tls$a" input.tls 4 4)
        (set! (array-ref (array-ref g.sections.slots 11).bytes 0) 1))
      (symbol! (&mut g) "_tls_start" 5 0 false)
      (symbol! (&mut g) "_tls_end" 6 0 false)
      (symbol! (&mut g) "__xl_a" 7 0 false)
      (symbol! (&mut g) "_tls_index" 10 0 true)
      (symbol! (&mut g) "_tls_used" 9 0 true)
      (address! (&mut g) 9 0 3 1)
      (unless (= case unrelocated-end) (address! (&mut g) 9 8 4 1))
      (unless
        (= case short-record)
        (address!
          (&mut g)
          9
          16
          (if (= case wrong-index)
            2
            6)
          1)
        (address! (&mut g) 9 24 5 1)
        (let
          [record : (&mut g (__tl_dyn-array u8))
            (&mut (array-ref g.sections.slots 9).bytes)]
          (le.set-u64! record 24 8)
          (when (= case zero-fill) (le.set-u32! record 32 4))
          (when (= case reserved-bits) (le.set-u32! record 36 1)))))
    (for [i (iterator.range 1 g.sections.len)]
      (graph.root! (&mut g) i (gc.Forced)))
    (match (graph.mark! (&mut g))
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])
    g))

(defstruct Linked
  (graph graph.Graph)
  (image linker.VerifiedImage))

(defenum ResultLinked
  (Ok Linked)
  (Err String))

(define (link [case : i64] [rebase : reloc.Rebase]) : ResultLinked
  (let
    [g (tls-graph case)]
    [s (imp.new)]
    (match (linker.image! (&mut g) (& s) false rebase)
      [(Ok image) (Ok (Linked g image))]
      [(Err why) (Err why)])))

(define (outcome [case : i64]) : String
  (match (link case (reloc.Fixed))
    [(Ok _) ""]
    [(Err why) why]))

(define (bytes-of [l : (& Linked)]) : (__tl_dyn-array u8)
  (buf.to-array (buf.from-bytes (buf.as-bytes (& l.image.bytes)))))

(define (file-of [out : (& (__tl_dyn-array u8))] [rva : i64]) : i64
  (for [i (iterator.range 0 (le.read-u16 out (+ layout.pe 6)))]
    (let
      [at (+ layout.table (* 40 i))]
      [va (le.read-u32 out (+ at 12))]
      (when
        (and (>= rva va) (< rva (+ va (le.read-u32 out (+ at 8)))))
        (return (+ (le.read-u32 out (+ at 20)) (- rva va))))))
  -1)

(define (directory [out : (& (__tl_dyn-array u8))]) : i64
  (file-of out (le.read-u32 out (+ layout.optional 112 72))))

(test
  pe-tls-rejects-each-planted-defect
  (let
    [cases : (Array i64 11)
      (array
        raw-row
        data-row
        addend-row
        rel32-row
        zero-fill
        reserved-bits
        wrong-index
        unrelocated-end
        short-record
        past-end
        huge-template)]
    [expected : (Array String 11)
      (array
        "TLS callback row .CRT$XLB+0x0 has no callback relocation"
        "TLS callback row .CRT$XLB+0x0 does not target a function in live code"
        "TLS callback row .CRT$XLB+0x0 has a nonzero addend"
        "TLS callback row .CRT$XLB+0x0 is not one ADDR64 relocation"
        "invalid TLS directory _tls_used: nonzero SizeOfZeroFill"
        "invalid TLS directory _tls_used: reserved Characteristics bits"
        "invalid TLS directory _tls_used: AddressOfIndex is not _tls_index"
        "invalid TLS directory _tls_used: raw data bounds do not relocate into .tls"
        "invalid TLS directory _tls_used: not a 40-byte record"
        "TLS template contribution .tls$a ends past EndAddressOfRawData"
        "PE section exceeds size limit")]
    (for [i (iterator.range 0 11)]
      (test.assert-string-eq
        (outcome (array-ref cases i))
        (string.copy (& (array-ref expected i)))
        "planted TLS defect"))))

;; The MSVC convention: the layout fills in the alignment nibble (4-byte
;; template, 0x300000), EndAddressOfRawData stays at `_tls_end`, and the
;; callback array skips the `.CRT$XLA` sentinel. Relinking is byte-identical.
(test
  pe-tls-consumes-msvc-directory
  (match (link consumed (reloc.Fixed))
    [(Err why) (test.assert-true false why)]
    [(Ok l)
      (let
        [out (bytes-of (& l))]
        [at (directory (& out))]
        [end (- (le.read-u64 (& out) (+ at 8)) layout.base-va)]
        [callbacks (- (le.read-u64 (& out) (+ at 24)) layout.base-va)]
        (test.assert-i64-eq
          (le.read-u32 (& out) (+ at 36))
          0x300000
          "Characteristics")
        (test.assert-i64-eq end l.image.tls.end "EndAddressOfRawData")
        (test.assert-i64-eq
          (le.byte-le-at (& out) (file-of (& out) end))
          0
          "end marker")
        (test.assert-i64-eq
          (le.read-u64 (& out) (file-of (& out) callbacks))
          (+ layout.base-va (le.read-u32 (& out) (+ layout.optional 20)) 16)
          "first callback")
        (match (link consumed (reloc.Fixed))
          [(Err why) (test.assert-true false why)]
          [(Ok again)
            (test.assert-string-eq
              (buf.bytes-to-string (buf.as-bytes (& again.image.bytes)))
              (buf.bytes-to-string (buf.as-bytes (& l.image.bytes)))
              "byte-identical relink")]))]))

;; Equal callback targets stay separate rows: the loader calls each.
(test
  pe-tls-keeps-duplicate-callbacks
  (match (link duplicate-rows (reloc.Fixed))
    [(Err why) (test.assert-true false why)]
    [(Ok l)
      (let
        [out (bytes-of (& l))]
        [rows
          (file-of
            (& out)
            (- (le.read-u64 (& out) (+ (directory (& out)) 24)) layout.base-va))]
        (test.assert-i64-eq
          (le.read-u64 (& out) rows)
          (le.read-u64 (& out) (+ rows 8))
          "duplicate row")
        (test.assert-i64-eq (le.read-u64 (& out) (+ rows 16)) 0 "terminator"))]))

;; With a dynamic base both conventions register every directory VA field and
;; callback row; a plan missing one is rejected by name.
(test
  pe-tls-dynamic-sites
  (for [case (iterator.range 0 2)]
    (match (link case (reloc.Dynamic))
      [(Err why) (test.assert-true false why)]
      [(Ok l)
        (let
          [out (bytes-of (& l))]
          [field (+ l.image.tls.address 8)]
          [kept
            (__tl_make-array i64 (- (array-length l.image.relocations.sites) 1))]
          [next : i64 0]
          (for [i (iterator.range 0 (array-length l.image.relocations.sites))]
            (unless
              (= (array-ref l.image.relocations.sites i) field)
              (set!
                (array-ref kept next)
                (array-ref l.image.relocations.sites i))
              (+= next 1)))
          (test.assert-i64-eq
            next
            (array-length kept)
            "EndAddressOfRawData site")
          (let
            [imports (imp.new)]
            [planned (reloc.Table (reloc.Dynamic) kept (__tl_make-array u8 0))]
            [exports (ex.none)]
            [verdict
              (match (verify.verify
                (& out)
                (& imports)
                l.image.entry
                (& l.image.tls)
                l.image.thunk
                (& planned)
                (& exports))
                [(Ok) ""]
                [(Err why) why])]
            (test.assert-string-eq
              verdict
              "invalid PE static TLS directory: VA field without a base relocation"
              "missing TLS site")))])))