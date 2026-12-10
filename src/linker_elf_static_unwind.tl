;; Bind each decoded FDE to its physical input code section. The codec
;; selects and encodes in text-relative coordinates so its exact byte size
;; is known before packing the read-only segment. Final layout translates
;; both coordinate origins without changing CFA programs or CIE distances.
;; The search header has one row per FDE, so its size is also known before
;; layout; its rows are written once both sections have final addresses.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import compiler_eh_frame as eh)
(import stdlib.byte_le as le)
(import stdlib.iterator)

(defstruct Prepared
  (section i64)
  (header i64)
  (rows (__tl_dyn-array eh.CompilerEhFrameRow)))

(defenum ResultPrepared
  (Ok Prepared)
  (Err String))

(defstruct Selections
  (rows (__tl_dyn-array eh.CompilerEhFrameSelection))
  (len i64))

(define (select-image!
  [g : (& g graph.Graph)]
  [image : (& eh.CompilerEhFrameImage)]
  [index : i64]
  [edge : i64]
  [records : i64]
  [selected : (&mut Selections)]) : graph.Status
  (let
    [count : i64 (array-length image.fdes)]
    [seen : (__tl_dyn-array bool) (__tl_make-array bool count)]
    [found : i64 0]
    (while (>= edge 0)
      (let
        [r : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        [sym : (& g graph.LinkSymbol) (& (array-ref g.symbols.slots r.symbol))]
        [id : i64 (input.find-location image r.offset)]
        (when
          (< id 0)
          (return (Err "eh_frame: relocation outside FDE location field")))
        (when
          (array-ref seen id)
          (return (Err "eh_frame: duplicate FDE relocation")))
        (set! (array-ref seen id) true)
        (+= found 1)
        ;; Every FDE refers to its physical input definition, including
        ;; named symbols in discarded COMDAT sections.
        (when
          (< sym.section 0)
          (return (Err "eh_frame: missing physical code owner")))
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
          ;; The GC core retained this FDE only through a live owner.
          (when
            (gc.live? (& g.gc) (+ records id))
            (set!
              (array-ref selected.rows selected.len)
              (eh.CompilerEhFrameSelection
                index
                id
                (+ owner.offset (+ sym.value r.addend))))
            (+= selected.len 1)))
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
          (and
            (< fixups.owner 0)
            (= (array-ref g.sections.slots fixups.section).class input.unwind))
          (let
            [s : (& g graph.LinkSection)
              (& (array-ref g.sections.slots fixups.section))]
            (when
              (graph.section-live? g s)
              (return (Err "direct reference to input .eh_frame")))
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
                (when (and (>= owner 0) (graph.live? g owner)) (+= live 1))
                (set! edge r.next)))))))
    (when
      (= count 0)
      (return (Ok (Prepared -1 -1 (__tl_make-array eh.CompilerEhFrameRow 0)))))
    (when
      (> live limits.max-records)
      (return (Err (graph.capacity! g "eh_frame: live FDE limit exceeded"))))
    (let
      [selected : Selections
        (Selections (__tl_make-array eh.CompilerEhFrameSelection live) 0)]
      [_ (try (layout.place-class! g input.code 0))]
      ;; Input decoded every frame table once; a table it could not decode is
      ;; decoded again here only to report why.
      (for [i (iterator.range 0 g.associated.len)]
        (let
          [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
          (when
            (and
              (< fixups.owner 0)
              (= (array-ref g.sections.slots fixups.section).class input.unwind))
            (when
              (< fixups.image 0)
              (match (eh.compiler-eh-frame-decode
                (& (array-ref g.sections.slots fixups.section).bytes)
                fixups.section
                (& limits))
                [(Err error) (return (Err error.message))]
                [(Ok _) (return (Err "eh_frame: input image missing"))]))
            (try
              (select-image!
                g
                (& (array-ref g.unwind-images.slots fixups.image))
                fixups.image
                fixups.first-edge
                fixups.records
                (&mut selected))))))
      (when
        (= live 0)
        (return (Ok (Prepared -1 -1 (__tl_make-array eh.CompilerEhFrameRow 0)))))
      (match (eh.compiler-eh-frame-encode
        (& g.unwind-images.slots)
        (& selected.rows)
        0
        (& limits))
        [(Err error) (Err error.message)]
        [(Ok output)
          (graph.add-synthetic-section!
            g
            (graph.LinkSection
              ".eh_frame"
              input.unwind
              8
              (array-length output.bytes)
              output.bytes
              -1
              -1
              0)
            (gc.TargetRuntime))
          (let
            [size : i64
              (+
                eh.compiler-eh-frame-header-size
                (* (array-length output.rows) 8))]
            (graph.add-synthetic-section!
              g
              (graph.LinkSection
                ".eh_frame_hdr"
                input.unwind-index
                4
                size
                (__tl_make-array u8 size)
                -1
                -1
                0)
              (gc.TargetRuntime))
            (Ok
              (Prepared (- g.sections.len 2) (- g.sections.len 1) output.rows)))]))))

;; `text-start` is the placed code class's file offset and `base` the address
;; offset 0 maps to: the static image base, or 0 in a PIE or DSO.
(define (relocate!
  [g : (&mut g graph.Graph)]
  [text-start : i64]
  [base : i64]
  [prepared : (& Prepared)]) : graph.Status
  (when
    (>= prepared.section 0)
    (let
      [section : (&mut g graph.LinkSection)
        (&mut (array-ref g.sections.slots prepared.section))]
      [text : i64 text-start]
      (for [i (iterator.range 0 (array-length prepared.rows))]
        (let
          [row : eh.CompilerEhFrameRow (array-ref prepared.rows i)]
          [field : i64 (+ row.fde-address 8)]
          [pc : i64 (- (+ text row.initial-location) (+ section.offset field))]
          (unless
            (eh.compiler-eh-frame-i32? pc)
            (return (Err "eh_frame: PC32 overflow")))
          (le.set-u32! (&mut section.bytes) field pc))))
    (let
      [frame : i64
        (+ base (array-ref g.sections.slots prepared.section).offset)]
      [text : i64 (+ base text-start)]
      [count : i64 (array-length prepared.rows)]
      [rows : (__tl_dyn-array eh.CompilerEhFrameRow)
        (__tl_make-array eh.CompilerEhFrameRow count)]
      [header : (&mut g graph.LinkSection)
        (&mut (array-ref g.sections.slots prepared.header))]
      [limits : eh.CompilerEhFrameLimits (eh.compiler-eh-frame-default-limits)]
      (for [i (iterator.range 0 count)]
        (let
          [row : eh.CompilerEhFrameRow (array-ref prepared.rows i)]
          (set!
            (array-ref rows i)
            (eh.CompilerEhFrameRow
              (+ text row.initial-location)
              row.range
              (+ frame row.fde-address)))))
      (match (eh.compiler-eh-frame-encode-header
        (& rows)
        (+ base header.offset)
        frame
        (& limits))
        [(Err error) (return (Err error.message))]
        [(NoHeader) (return (Err "eh_frame_hdr: live FDEs without a header"))]
        [(Ok bytes)
          (unless
            (= (array-length bytes) header.size)
            (return (Err "eh_frame_hdr: size differs from its plan")))
          (set! header.bytes bytes)])))
  (Ok))