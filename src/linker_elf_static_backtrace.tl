;; Runtime map rows contain two code addresses, two counted strings, and
;; source coordinates. Bind the addresses to physical input sections (including
;; a one-past-end label), independently of global symbol resolution.
(import linker_static_graph as graph)
(import linker_elf_static_input as input)
(import linker_elf_static_layout as layout)
(import stdlib.byte_le as le)
(import stdlib.byte_buf_core as buf)
(import stdlib.iterator)

(define max-table : i64
  67108864)

(define (prepare-map!
  [g : (&mut g graph.Graph)]
  [fixups : graph.AssociatedFixups]
  [strings : (&mut buf.ByteBufBuilder)]) : graph.Status
  (let
    [size : i64 (array-ref g.sections.slots fixups.section).size]
    [fields : (__tl_dyn-array i64) (__tl_make-array i64 (/ size 16))]
    [edge : i64 fixups.first-edge]
    ;; Index the four required RELAs so the serialized string pool follows
    ;; row and field order even when the input relocation table is permuted.
    (while (>= edge 0)
      (let
        [r : (& g graph.LinkEdge) (& (array-ref g.edges.slots edge))]
        [field : i64 (% r.offset 64)]
        (unless
          (and
            (= r.kind 1)
            (>= r.offset 0)
            (< r.offset size)
            (or (= field 0) (= field 8) (= field 16) (= field 32)))
          (return (Err "invalid backtrace map relocation")))
        (let
          [slot : i64
            (+
              (* (/ r.offset 64) 4)
              (if (= field 32)
                3
                (/ field 8)))]
          (when
            (!= (array-ref fields slot) 0)
            (return (Err "duplicate backtrace map relocation")))
          (set! (array-ref fields slot) (+ edge 1)))
        (set! edge r.next)))
    (for [i (iterator.range 0 (array-length fields))]
      (let
        [id : i64 (- (array-ref fields i) 1)]
        (when (< id 0) (return (Err "missing backtrace map relocation")))
        (let
          [r : (& g graph.LinkEdge) (& (array-ref g.edges.slots id))]
          [sym : (& g graph.LinkSymbol)
            (& (array-ref g.symbols.slots r.symbol))]
          [_ : unit
            (when
              (< sym.section 0)
              (return
                (Err "backtrace relocation requires an object definition")))]
          [target : (& g graph.LinkSection)
            (& (array-ref g.sections.slots sym.section))]
          [field : i64 (% i 4)]
          [value : i64 0]
          (unless
            (and
              (>= r.addend (- 0 sym.value))
              (<= r.addend (- target.size sym.value)))
            (return (Err "backtrace address outside target section")))
          (set! value (+ sym.value r.addend))
          (if (< field 2)
            (begin
              (unless
                (= sym.section fixups.owner)
                (return (Err "backtrace code endpoint outside owner")))
              (when
                (and
                  (= field 1)
                  (<=
                    value
                    (le.read-u64
                      (& (array-ref g.sections.slots fixups.section).bytes)
                      (- r.offset 8))))
                (return (Err "empty or reversed backtrace code range"))))
            (let
              [length : i64
                (le.read-u64
                  (& (array-ref g.sections.slots fixups.section).bytes)
                  (+ r.offset 8))]
              (unless
                (and
                  (= target.class input.backtrace-strings)
                  (>= length 0)
                  (<= length (- target.size value)))
                (return (Err "invalid backtrace string span")))
              (when
                (> (+ strings.len length) max-table)
                (return
                  (Err
                    (graph.capacity! g "backtrace strings exceed runtime limit"))))
              (buf.byte-buf-builder-append-array-range
                strings
                (& target.bytes)
                value
                length)
              (set! value (- strings.len length))))
          (le.set-u64!
            (&mut (array-ref g.sections.slots fixups.section).bytes)
            r.offset
            value))))
    (Ok)))

(define (prepare! [g : (&mut g graph.Graph)]) : graph.Status
  (let
    [strings : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [total : i64 0]
    [present : bool false]
    (for [i (iterator.range 0 g.sections.len)]
      (when
        (and
          (array-ref g.sections.slots i).live
          (= (array-ref g.sections.slots i).class input.backtrace-strings))
        (return (Err "direct reference to backtrace string contribution"))))
    (for [i (iterator.range 0 g.associated.len)]
      (let
        [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
        (when
          (and
            (>= fixups.owner 0)
            (array-ref g.sections.slots fixups.section).live)
          (unless
            (array-ref g.sections.slots fixups.owner).live
            (return (Err "backtrace map has no live owner")))
          (set! present true)
          (+= total (array-ref g.sections.slots fixups.section).size)
          (when
            (> total max-table)
            (return
              (Err (graph.capacity! g "backtrace map exceeds runtime limit"))))
          (try (prepare-map! g fixups (&mut strings))))))
    (when
      present
      (graph.add-section!
        g
        (graph.LinkSection
          "tl_backtrace_string_data"
          input.backtrace-strings
          1
          strings.len
          (buf.byte-buf-builder-to-array (& strings))
          -1
          -1
          -1
          -1
          true
          0)))
    (Ok)))

(define (relocate!
  [out : (&mut (__tl_dyn-array u8))]
  [g : (& g graph.Graph)]
  [p : (& layout.Plan)]) : unit
  (for [i (iterator.range 0 g.associated.len)]
    (let
      [fixups : graph.AssociatedFixups (array-ref g.associated.slots i)]
      [map : (& g graph.LinkSection)
        (& (array-ref g.sections.slots fixups.section))]
      (when
        (and (>= fixups.owner 0) map.live)
        (let
          [code : i64
            (+
              layout.image-base
              (array-ref g.sections.slots fixups.owner).offset)]
          [strings : i64
            (+
              layout.image-base
              (array-ref p.ranges input.backtrace-strings).start)]
          (for [row (iterator.range 0 (/ map.size 64))]
            (let
              [pos : i64 (+ map.offset (* row 64))]
              (for [field (iterator.range 0 4)]
                (let
                  [at : i64
                    (+
                      pos
                      (if (= field 3)
                        32
                        (* field 8)))]
                  (le.set-u64!
                    out
                    at
                    (+
                      (le.read-u64 out at)
                      (if (< field 2)
                        code
                        strings))))))))))))