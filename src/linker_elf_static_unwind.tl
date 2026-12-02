;; Bind each decoded FDE to its physical input code section. The codec
;; selects and encodes in text-relative coordinates so its exact byte size
;; is known before packing the read-only segment. Final layout translates
;; both coordinate origins without changing CFA programs or CIE distances.
(import linker_static_graph as graph)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import compiler_eh_frame as eh)
(import stdlib.byte_le as le)
(import stdlib.iterator)

(defstruct Prepared
  (section i64)
  (rows (__tl_dyn-array eh.CompilerEhFrameRow)))

(defenum ResultPrepared
  (Ok Prepared)
  (Err String))

;; The decoder emits FDEs in physical record order. RELAs may be permuted.
(define (find-location [image : (& eh.CompilerEhFrameImage)] [offset : i64]) : i64
  (let
    [lo : i64 0]
    [hi : i64 (array-length image.fdes)]
    (while (< lo hi)
      (let
        [mid : i64 (/ (+ lo hi) 2)]
        (if (< (array-ref image.fdes mid).location-offset offset)
          (set! lo (+ mid 1))
          (set! hi mid))))
    (if (and
      (< lo (array-length image.fdes))
      (= (array-ref image.fdes lo).location-offset offset))
      lo
      -1)))

(defstruct Selections
  (rows (__tl_dyn-array eh.CompilerEhFrameSelection))
  (len i64))

(define (select-image!
  [g : (& g graph.Graph)]
  [image : (& eh.CompilerEhFrameImage)]
  [index : i64]
  [edge : i64]
  [selected : (&mut Selections)]) : graph.Status
  (let
    [count : i64 (array-length image.fdes)]
    [seen : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [found : i64 0]
    (while (>= edge 0)
      (let
        [r : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots r.symbol))]
        [id : i64 (find-location image r.offset)]
        (when
          (< id 0)
          (return (Err "eh_frame: relocation outside FDE location field")))
        (when
          (array-ref seen id)
          (return (Err "eh_frame: duplicate FDE relocation")))
        (set! (array-ref seen id) true)
        (+= found 1)
        ;; A losing COMDAT can retain its physical section symbol for DWARF.
        ;; Validate its extent before dropping the FDE for the discarded code.
        (when
          (>= sym.section 0)
          (let
            [owner : (& g graph.LinkSection)
              (& (array-ref g.sections.slots sym.section))]
            [range : i64 (array-ref image.fdes id).range]
            (unless
              (and
                (or
                  (= owner.class input.code)
                  (= owner.class input.discarded-code))
                (>= r.addend (- 0 sym.value))
                (<= r.addend (- (- owner.size sym.value) range)))
              (return (Err "eh_frame: FDE range outside code owner")))
            (when
              owner.live
              (set!
                (array-ref selected.rows selected.len)
                (eh.CompilerEhFrameSelection
                  index
                  id
                  (+ owner.offset (+ sym.value r.addend))))
              (+= selected.len 1))))
        (set! edge r.next)))
    (unless (= found count) (return (Err "eh_frame: missing FDE relocation")))
    (Ok)))

(define (prepare! [g : (&mut g graph.Graph)]) : ResultPrepared
  (let
    [count : i64 0]
    [live : i64 0]
    [limits : eh.CompilerEhFrameLimits (eh.compiler-eh-frame-default-limits)]
    [total : i64 0]
    (for [i (iterator.range 0 g.associated.len)]
      (let
        [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
        (when
          (< fixups.owner 0)
          (let
            [s : (& g graph.LinkSection)
              (& (array-ref g.sections.slots fixups.section))]
            (when s.live (return (Err "direct reference to input .eh_frame")))
            (+= total s.size)
            (when
              (> total limits.max-input-bytes)
              (return
                (Err (graph.capacity! g "eh_frame: input byte limit exceeded")))))
          (+= count 1)
          (let
            [edge : i64 fixups.first-edge]
            (while (>= edge 0)
              (let
                [r : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
                [owner : i64 (array-ref g.symbols.slots r.symbol).section]
                (when
                  (and (>= owner 0) (array-ref g.sections.slots owner).live)
                  (+= live 1))
                (set! edge r.next)))))))
    (when
      (= count 0)
      (return (Ok (Prepared -1 (__tl_make-array eh.CompilerEhFrameRow 0)))))
    (when
      (> live limits.max-records)
      (return (Err (graph.capacity! g "eh_frame: live FDE limit exceeded"))))
    (let
      [images : (__tl_dyn-array eh.CompilerEhFrameImage)
        (__tl_make-array eh.CompilerEhFrameImage count)]
      [selected : Selections
        (Selections (__tl_make-array eh.CompilerEhFrameSelection live) 0)]
      [index : i64 0]
      [_ (try (layout.place-class! g input.code 0))]
      (for [i (iterator.range 0 g.associated.len)]
        (let
          [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
          (when
            (< fixups.owner 0)
            (match (eh.compiler-eh-frame-decode
              (& (array-ref g.sections.slots fixups.section).bytes)
              fixups.section
              (& limits))
              [(Err error) (return (Err error.message))]
              [(Ok image)
                (try
                  (select-image!
                    g
                    (& image)
                    index
                    fixups.first-edge
                    (&mut selected)))
                (set! (array-ref images index) image)])
            (+= index 1))))
      (when
        (= live 0)
        (return (Ok (Prepared -1 (__tl_make-array eh.CompilerEhFrameRow 0)))))
      (match (eh.compiler-eh-frame-encode
        (& images)
        (& selected.rows)
        0
        (& limits))
        [(Err error) (Err error.message)]
        [(Ok output)
          (graph.add-section!
            g
            (graph.LinkSection
              ".eh_frame"
              input.unwind
              8
              (array-length output.bytes)
              output.bytes
              -1
              -1
              -1
              -1
              true
              0))
          (Ok (Prepared (- g.sections.len 1) output.rows))]))))

(define (relocate!
  [g : (&mut g graph.Graph)]
  [p : (& layout.Plan)]
  [prepared : (& Prepared)]) : graph.Status
  (when
    (>= prepared.section 0)
    (let
      [section : (&mut g graph.LinkSection)
        (&mut (array-ref g.sections.slots prepared.section))]
      [text : i64 (array-ref p.ranges input.code).start]
      (for [i (iterator.range 0 (array-length prepared.rows))]
        (let
          [row : eh.CompilerEhFrameRow (array-ref prepared.rows i)]
          [field : i64 (+ row.fde-address 8)]
          [pc : i64 (- (+ text row.initial-location) (+ section.offset field))]
          (unless
            (eh.compiler-eh-frame-i32? pc)
            (return (Err "eh_frame: PC32 overflow")))
          (le.set-u32! (&mut section.bytes) field pc)))))
  (Ok))