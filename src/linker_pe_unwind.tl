;; Live AMD64 `.pdata` contributions before layout. Each 12-byte
;; RUNTIME_FUNCTION row carries one ADDR32NB per field: BeginAddress and
;; EndAddress into live code, UnwindInfoAddress into live `.xdata`. A
;; malformed row fails here, naming its input, before any output. Associative
;; rows follow their code through selection and GC, which rejects a live
;; reference into a discarded section. `linker_pe_verify` sorts the serialized
;; table and validates every UNWIND_INFO.
(import linker_static_graph as graph)
(import linker_pe_input as input)
(import linker_explain_render as explain_render)
(import stdlib.format)
(import stdlib.iterator)
(import stdlib.string)

(define addr32nb : i64
  3)

(define (target-class [g : (& g graph.Graph)] [e : (& g graph.LinkEdge)]) : i64
  (let
    [id (graph.winner g e.symbol)]
    [section
      (if (< id 0)
        -1
        (array-ref g.symbols.slots id).section)]
    (if (and (>= section 0) (graph.live? g section))
      (array-ref g.sections.slots section).class
      -1)))

(define (row-failure
  [g : (& graph.Graph)]
  [section : i64]
  [offset : i64]
  [why : (& str)]) : graph.Status
  (Err
    (format.format
      "runtime function at +{:#x} of {}: {}"
      offset
      (explain_render.section-label g section)
      (string.copy why))))

(define (rows! [g : (& g graph.Graph)] [section : i64]) : graph.Status
  (let
    [s : (& g graph.LinkSection) (& (array-ref g.sections.slots section))]
    [seen (__tl_make-array bool (/ s.size 4))]
    [edge s.first-edge]
    (when
      (!= (% s.size 12) 0)
      (return (row-failure g section 0 "partial RUNTIME_FUNCTION")))
    (while (>= edge 0)
      (let
        [e : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        [row (* 12 (/ e.offset 12))]
        [unwind? (= (% e.offset 12) 8)]
        (unless
          (and
            (= e.kind addr32nb)
            (= (% e.offset 4) 0)
            (>= e.offset 0)
            (< e.offset s.size)
            (not (array-ref seen (/ e.offset 4))))
          (return (row-failure g section row "field is not one ADDR32NB")))
        (unless
          (=
            (target-class g e)
            (if unwind?
              input.xdata
              input.code))
          (return
            (row-failure
              g
              section
              row
              (if unwind?
                "UnwindInfoAddress is not live .xdata"
                "function range is not live code"))))
        (set! (array-ref seen (/ e.offset 4)) true)
        (set! edge e.next)))
    (for [field (iterator.range 0 (/ s.size 4))]
      (unless
        (array-ref seen field)
        (return
          (row-failure g section (* 12 (/ field 3)) "field without relocation"))))
    (Ok)))

(define (check [g : (& g graph.Graph)]) : graph.Status
  (for [i (iterator.range 1 g.sections.len)]
    (when
      (and
        (= (array-ref g.sections.slots i).class input.pdata)
        (graph.live? g i))
      (try (rows! g i))))
  (Ok))