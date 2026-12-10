;; AMD64 unwind data: the final-image UNWIND_INFO validator over hand-built
;; `.xdata` bytes, and the pre-layout `.pdata` row check over synthetic graphs.
(import compiler_runtime_bindings as runtime)
(import linker_gc_core as gc)
(import linker_pe_base_reloc as reloc)
(import linker_pe_imports as imp)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_pe_static as linker)
(import linker_pe_unwind as unwind)
(import linker_pe_verify as verify)
(import linker_static_graph as graph)
(import stdlib.byte_le as le)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.test)

;; `.text` spans RVA 0x1000..0x1100 and `.xdata` 0x2000..0x2020, which sits
;; at file offset 0 of `bytes`.
(define (record-failure
  [bytes : (& (Array i64 32))]
  [address : i64]
  [length : i64]) : String
  (let
    [out (__tl_make-array u8 32)]
    [xdata (layout.Span 32 0x2000 0 32 1 4)]
    [code (layout.Span 0x100 0x1000 0x400 0x200 2 16)]
    (for [i (iterator.range 0 32)]
      (set! (array-ref out i) (cast (array-ref (deref bytes) i) : u8)))
    (verify.unwind-failure
      (& out)
      (& xdata)
      (& code)
      address
      length
      verify.max-chain)))

(define (record [head : (Array i64 16)] [tail : (Array i64 16)]) : (Array
    i64
    32)
  (let
    [out : (Array i64 32) (make-array i64 32)]
    (for [i (iterator.range 0 16)]
      (set! (array-ref out i) (array-ref head i))
      (set! (array-ref out (+ i 16)) (array-ref tail i)))
    out))

(define (zeros) : (Array i64 16)
  (make-array i64 16))

;; Bytes 0..3 header, 4.. codes; a second record, when present, starts at
;; byte 16 (RVA 0x2010).
(define (bytes16
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [g : i64]
  [h : i64]
  [i : i64]
  [j : i64]
  [k : i64]
  [l : i64]
  [m : i64]
  [n : i64]
  [o : i64]
  [p : i64]) : (Array i64 16)
  (array a b c d e f g h i j k l m n o p))

;; A chained record at 0x2010 back to the record at `unwind` for
;; `begin`..`begin`+0x10.
(define (chain-to [unwind : i64] [begin : i64]) : (Array i64 16)
  (bytes16
    0x21
    0
    0
    0
    (bit-and begin 0xff)
    (shr begin 8)
    0
    0
    (bit-and (+ begin 0x10) 0xff)
    (shr (+ begin 0x10) 8)
    0
    0
    (bit-and unwind 0xff)
    (shr unwind 8)
    0
    0))

(test
  pe-unwind-info-forms
  (let
    ;; One ALLOC_SMALL 40-byte frame with a 4-byte prolog.
    [alloc (bytes16 1 4 1 0 4 0x42 0 0 0 0 0 0 0 0 0 0)]
    [cases : (Array (Array i64 32) 17)
      (array
        (record alloc (zeros))
        (record (bytes16 2 4 1 0 4 0x42 0 0 0 0 0 0 0 0 0 0) (zeros))
        (record (bytes16 0x39 4 1 0 4 0x42 0 0 0 0 0 0 0 0 0 0) (zeros))
        ;; EHANDLER: handler RVA after the (padded) codes.
        (record (bytes16 9 4 1 0 4 0x42 0 0 0x10 0x10 0 0 0 0 0 0) (zeros))
        (record (bytes16 9 4 1 0 4 0x42 0 0 0 0x50 0 0 0 0 0 0) (zeros))
        ;; CHAININFO: a valid link, a cycle, a misaligned target and a
        ;; chained function outside `.text`.
        (record alloc (chain-to 0x2000 0x1000))
        (record alloc (chain-to 0x2010 0x1000))
        (record alloc (chain-to 0x2001 0x1000))
        (record alloc (chain-to 0x2000 0x5000))
        ;; PUSH_MACHFRAME with and without an error code, then an invalid one.
        (record (bytes16 1 0 1 0 0 0x1a 0 0 0 0 0 0 0 0 0 0) (zeros))
        (record (bytes16 1 0 1 0 0 0x2a 0 0 0 0 0 0 0 0 0 0) (zeros))
        ;; Version-2 epilog code.
        (record (bytes16 1 0 1 0 0 0x06 0 0 0 0 0 0 0 0 0 0) (zeros))
        ;; Codes out of prolog order.
        (record (bytes16 1 8 2 0 4 0x02 8 0x30 0 0 0 0 0 0 0 0) (zeros))
        ;; A prolog longer than the 16-byte function.
        (record (bytes16 1 0x20 1 0 4 0x42 0 0 0 0 0 0 0 0 0 0) (zeros))
        ;; A frame register without UWOP_SET_FPREG.
        (record (bytes16 1 0 0 5 0 0 0 0 0 0 0 0 0 0 0 0) (zeros))
        ;; ALLOC_LARGE whose size slot is missing, then an unaligned one.
        (record (bytes16 1 4 1 0 4 0x01 0 0 0 0 0 0 0 0 0 0) (zeros))
        (record (bytes16 1 4 3 0 4 0x11 5 0 0 0 0 0 0 0 0 0) (zeros)))]
    [expected : (Array String 17)
      (array
        ""
        "unsupported UNWIND_INFO version or flags"
        "unsupported UNWIND_INFO version or flags"
        ""
        "exception handler outside .text"
        ""
        "chained UNWIND_INFO too deep or cyclic"
        "chained UNWIND_INFO outside .xdata"
        "chained function outside .text"
        ""
        "invalid UWOP_PUSH_MACHFRAME"
        "unknown unwind code"
        "unwind codes out of prolog order"
        "prolog longer than the function"
        "frame register without UWOP_SET_FPREG"
        "truncated unwind code"
        "unaligned stack allocation")]
    (for [i (iterator.range 0 17)]
      (test.assert-string-eq
        (record-failure
          (& (array-ref cases i))
          (if (and (>= i 5) (<= i 8))
            0x2010
            0x2000)
          16)
        (string.copy (& (array-ref expected i)))
        "UNWIND_INFO form"))))

(define (symbol!
  [g : (&mut graph.Graph)]
  [name : (& str)]
  [section : i64]
  [offset : i64]
  [global? : bool]) : unit
  (match (imp.symbol! g (string.copy name) section offset global?)
    [(Ok) unit]
    [(Err why) (test.assert-true false why)]))

(define ok : i64
  0)
(define missing-field : i64
  1)
(define end-in-xdata : i64
  2)
(define unwind-in-code : i64
  3)
(define absolute-kind : i64
  4)

;; Sections 1 `.text`, 2 `.xdata` and 3 `.pdata`. Symbols 0 the entry (the
;; function), 1 `f_end` and 2 `info`. Discarded targets never get this far:
;; GC rejects a live reference into a discarded section.
(define (pdata-graph [case : i64]) : graph.Graph
  (let
    [g (graph.new)]
    [code (__tl_make-array u8 16)]
    [info (__tl_make-array u8 8)]
    (set! (array-ref code 0) 0xc3)
    (set! (array-ref info 0) 1)
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".text" input.code 16 16 code -1 -1 0))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".xdata" input.xdata 4 8 info -1 -1 0))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection
        ".pdata"
        input.pdata
        4
        12
        (__tl_make-array u8 12)
        -1
        -1
        0))
    (symbol! (&mut g) (& runtime.windows-process-entry) 1 0 true)
    (symbol! (&mut g) "f_end" 1 1 false)
    (symbol! (&mut g) "info" 2 0 false)
    (let
      [targets : (Array i64 3)
        (array
          0
          (if (= case end-in-xdata)
            2
            1)
          (if (= case unwind-in-code)
            1
            2))]
      (for [field (iterator.range 0 3)]
        (unless
          (and (= case missing-field) (= field 1))
          (graph.add-edge!
            (&mut g)
            3
            (graph.LinkEdge
              (array-ref targets field)
              (* 4 field)
              (if (and (= case absolute-kind) (= field 2))
                2
                3)
              0
              -1)))))
    (for [i (iterator.range 1 4)]
      (graph.root! (&mut g) i (gc.Forced)))
    (match (graph.mark! (&mut g))
      [(Ok) unit]
      [(Err why) (test.assert-true false why)])
    g))

(define (outcome [case : i64]) : String
  (let
    [g (pdata-graph case)]
    [s (imp.new)]
    (match (linker.image! (&mut g) (& s) false (reloc.Fixed))
      [(Ok _) ""]
      [(Err why) why])))

(test
  pe-unwind-rows-before-layout
  (let
    [cases : (Array i64 5)
      (array ok missing-field end-in-xdata unwind-in-code absolute-kind)]
    [expected : (Array String 5)
      (array
        ""
        "runtime function at +0x0 of .pdata in linker-generated input: field without relocation"
        "runtime function at +0x0 of .pdata in linker-generated input: function range is not live code"
        "runtime function at +0x0 of .pdata in linker-generated input: UnwindInfoAddress is not live .xdata"
        "runtime function at +0x0 of .pdata in linker-generated input: field is not one ADDR32NB")]
    (for [i (iterator.range 0 5)]
      (test.assert-string-eq
        (outcome (array-ref cases i))
        (string.copy (& (array-ref expected i)))
        "runtime function row"))))