;; Data-directory slots and the load-config handoff for #7092.
(import compiler_runtime_bindings as runtime)
(import linker_gc_core as gc)
(import linker_pe_base_reloc as reloc)
(import linker_pe_exports as ex)
(import linker_pe_imports as imp)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_static_graph as graph)
(import stdlib.byte_le as le)
(import stdlib.string)
(import stdlib.test)

(define (claim-failure
  [d : (&mut layout.Directories)]
  [slot : i64]
  [rva : i64]
  [size : i64]) : String
  (match (layout.claim! d slot rva size)
    [(Ok) ""]
    [(Err why) why]))

(test
  pe-directory-slots-have-one-owner
  (let
    [d (layout.directories)]
    (test.assert-string-eq
      (claim-failure (&mut d) layout.export-slot 0 0)
      ""
      "empty table claim")
    (test.assert-string-eq
      (claim-failure (&mut d) layout.export-slot 0x2000 40)
      "PE data directory 0 claimed twice"
      "second owner")
    (test.assert-string-eq
      (claim-failure (&mut d) 16 0x2000 40)
      "unknown PE data directory 16"
      "slot range")
    (test.assert-string-eq
      (claim-failure (&mut d) layout.tls-slot 0 40)
      "invalid PE data directory 9 claim (0x0, 0x28)"
      "half-empty claim")
    (test.assert-string-eq
      (claim-failure (&mut d) layout.tls-slot 0x100000000 40)
      "invalid PE data directory 9 claim (0x100000000, 0x28)"
      "RVA width")))

;; The AMD64 load-config baseline #7092 renders.
(define load-config-size : i64
  192)

(defstruct LoadConfig
  (graph graph.Graph)
  (plan layout.Plan)
  (section i64))

(defenum ResultLoadConfig
  (Ok LoadConfig)
  (Err String))

;; The #7092 handoff fixture. Before layout the producer reserves one bounded,
;; 8-byte aligned contribution in read-only data; layout places it; the
;; producer then reads its final RVA, renders into it and claims the Load
;; Config slot once with (RVA, 192). Nothing is appended after layout.
(define (load-config-fixture) : ResultLoadConfig
  (let
    [g (graph.new)]
    [code (__tl_make-array u8 1)]
    (set! (array-ref code 0) 0xc3)
    (graph.add-section!
      (&mut g)
      (graph.LinkSection "" 0 1 0 (__tl_make-array u8 0) -1 -1 0))
    (graph.discard! (&mut g) 0 (gc.NotAllocated))
    (graph.add-section!
      (&mut g)
      (graph.LinkSection ".text" input.code 16 1 code -1 -1 0))
    (try
      (imp.symbol!
        (&mut g)
        (string.copy (& runtime.windows-process-entry))
        1
        0
        true))
    (graph.root! (&mut g) 1 (gc.Forced))
    (try (graph.mark! (&mut g)))
    (let
      [section g.sections.len]
      (imp.section!
        (&mut g)
        ".rdata$loadcfg"
        input.rodata
        8
        load-config-size
        (gc.TargetRuntime))
      (match (layout.plan! (&mut g) false)
        [(Ok p) (Ok (LoadConfig g p section))]
        [(Err why) (Err why)]))))

(test
  pe-load-config-handoff
  (match (load-config-fixture)
    [(Err why) (test.assert-true false why)]
    [(Ok f)
      (let
        [rva (layout.contribution-rva (& f.graph) (& f.plan) f.section)]
        [ro (array-ref f.plan.sections input.rodata)]
        [d (layout.directories)]
        [out (__tl_make-array u8 f.plan.file-size)]
        (test.assert-true
          (and
            (= (% rva 8) 0)
            (>= rva ro.rva)
            (<= (+ rva load-config-size) (+ ro.rva ro.size)))
          "placed inside .rdata")
        (test.assert-i64-eq
          (array-ref layout.permissions input.rodata)
          0x40000040
          "read-only, not executable")
        (match (layout.claim!
          (&mut d)
          layout.load-config-slot
          rva
          load-config-size)
          [(Ok) unit]
          [(Err why) (test.assert-true false why)])
        (test.assert-string-eq
          (claim-failure (&mut d) layout.load-config-slot rva load-config-size)
          "PE data directory 10 claimed twice"
          "one owner")
        (layout.headers!
          (&mut out)
          (& f.plan)
          (array-ref f.plan.sections input.code).rva
          (& d)
          (& (reloc.Fixed))
          (& (ex.none)))
        (test.assert-i64-eq
          (le.read-u32 (& out) (+ layout.optional 112 80))
          rva
          "Load Config RVA")
        (test.assert-i64-eq
          (le.read-u32 (& out) (+ layout.optional 116 80))
          load-config-size
          "Load Config size"))]))