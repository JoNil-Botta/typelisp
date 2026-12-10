;; Merge the live GNU SFrame v3 descriptors into one `.sframe` output. The
;; merged table is ordered and size-planned in text-relative coordinates so
;; its exact byte size is known before packing the read-only segment; final
;; layout only shifts function starts, which the canonical encoder writes
;; field-PC-relative with the sorted flag set.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_elf_sframe as sframe)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import compiler_sframe_v3 as sf)
(import stdlib.iterator)

(defstruct Prepared
  (section i64)
  (image sf.CompilerSframeV3Image))

(defenum ResultPrepared
  (Ok Prepared)
  (Err String))

(define (input-table?
  [g : (& g graph.Graph)]
  [fixups : (& graph.AssociatedFixups)]) : bool
  (and
    (< fixups.owner 0)
    (= (array-ref g.sections.slots fixups.section).class input.sframe)))

;; Visit each function-start relocation of a decoded input table and record
;; the descriptors the GC core retained through a live code owner.
(define (select!
  [g : (& g graph.Graph)]
  [fixups : (& graph.AssociatedFixups)]
  [selected : (&mut (__tl_dyn-array sframe.Selection))]
  [len : i64]) : i64
  (let
    [image : (& g sf.CompilerSframeV3Image)
      (& (array-ref g.sframe-images.slots fixups.image))]
    [edge : i64 fixups.first-edge]
    [n : i64 len]
    (while (>= edge 0)
      (let
        [r : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        [id : i64 (sframe.find-function image r.offset)]
        (when
          (gc.live? (& g.gc) (+ fixups.records id))
          (let
            [sym : (& g graph.LinkSymbol)
              (& (array-ref g.symbols.slots r.symbol))]
            (set!
              (array-ref selected n)
              (sframe.Selection
                fixups.image
                id
                (+
                  (array-ref g.sections.slots sym.section).offset
                  (+ sym.value r.addend))))
            (+= n 1)))
        (set! edge r.next)))
    n))

(define (prepare! [g : (&mut g graph.Graph)]) : ResultPrepared
  (let
    [none : Prepared (Prepared -1 (sframe.empty-image))]
    [tables : i64 0]
    [live : i64 0]
    (for [i (iterator.range 0 g.associated.len)]
      (let
        [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
        (when
          (input-table? g (& fixups))
          (when
            (graph.section-live?
              g
              (& (array-ref g.sections.slots fixups.section)))
            (return (Err "direct reference to input .sframe")))
          (+= tables 1)
          (for [id
            (iterator.range
              0
              (array-length
                (array-ref g.sframe-images.slots fixups.image).functions))]
            (when (gc.live? (& g.gc) (+ fixups.records id)) (+= live 1))))))
    ;; No live descriptor leaves no `.sframe` and no PT_GNU_SFRAME.
    (when (or (= tables 0) (= live 0)) (return (Ok none)))
    (let
      [selected : (__tl_dyn-array sframe.Selection)
        (__tl_make-array sframe.Selection live)]
      [n : i64 0]
      [_ (try (layout.place-class! g input.code 0))]
      [limits : sf.CompilerSframeV3Limits
        (sf.compiler-sframe-v3-default-limits)]
      [policy : sf.CompilerSframeV3Policy (sf.compiler-sframe-v3-policy)]
      (for [i (iterator.range 0 g.associated.len)]
        (let
          [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
          (when
            (input-table? g (& fixups))
            (set! n (select! g (& fixups) (&mut selected) n)))))
      (let
        [image : sf.CompilerSframeV3Image
          (try (sframe.merge (& g.sframe-images.slots) (& selected)))]
        (match (sf.compiler-sframe-v3-plan-with-policy
          (& image)
          (& policy)
          (& limits))
          [(Err error) (Err (sframe.codec-error (& error)))]
          [(Ok plan)
            (graph.add-synthetic-section!
              g
              (graph.LinkSection
                ".sframe"
                input.sframe
                8
                plan.total-bytes
                (__tl_make-array u8 plan.total-bytes)
                -1
                -1
                0)
              (gc.TargetRuntime))
            (Ok (Prepared (- g.sections.len 1) image))])))))

;; Shift each text-relative start to its final address and encode the table
;; at the final `.sframe` address. `text-start` and `base` are as for
;; `linker_elf_static_unwind.relocate!`.
(define (relocate!
  [g : (&mut g graph.Graph)]
  [text-start : i64]
  [base : i64]
  [prepared : Prepared]) : graph.Status
  (when
    (>= prepared.section 0)
    (let
      [image : sf.CompilerSframeV3Image prepared.image]
      [text : i64 (+ base text-start)]
      [section : (&mut g graph.LinkSection)
        (&mut (array-ref g.sections.slots prepared.section))]
      [limits : sf.CompilerSframeV3Limits
        (sf.compiler-sframe-v3-default-limits)]
      [policy : sf.CompilerSframeV3Policy (sf.compiler-sframe-v3-policy)]
      (for [i (iterator.range 0 (array-length image.functions))]
        (+= (array-ref image.functions i).start-address text))
      (match (sf.compiler-sframe-v3-encode-with-policy
        (& image)
        (+ base section.offset)
        (& policy)
        (& limits))
        [(Err error) (return (Err (sframe.codec-error (& error))))]
        [(Ok bytes)
          (unless
            (= (array-length bytes) section.size)
            (return (Err "sframe: size differs from its plan")))
          (set! section.bytes bytes)])))
  (Ok))