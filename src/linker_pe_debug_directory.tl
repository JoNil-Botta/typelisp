;; Slot 6 for one mapped CodeView record. The directory owns its table,
;; alignment and file/RVA translations. The consumer owns the payload format.
(import linker_static_graph as graph)
(import linker_gc_core as gc)
(import linker_pe_input as input)
(import linker_pe_layout as layout)
(import linker_pe_verify as verify)
(import linker_pe_imports as imp)
(import stdlib.byte_buf_core as bytes)
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.string)

(define entry-size : i64
  28)
(define contribution-name
  ".rdata$debug")

(defstruct Claim
  (section i64))

(defenum Reserved
  (Ok Claim)
  (Err String))

(defenum PayloadOffset
  (Ok i64)
  (Err String))

(define (reserve-codeview! [g : (&mut graph.Graph)] [size : i64]) : Reserved
  (unless
    (and (> size 0) (<= size (- input.max-bytes entry-size)))
    (return (Err "invalid debug directory payload size")))
  (let
    [id g.sections.len]
    (imp.section!
      g
      (string.copy (& contribution-name))
      input.rodata
      4
      (+ entry-size size)
      (gc.TargetRuntime))
    (Ok (Claim id))))

;; Decode the final PE section table independently of Plan. This profile places
;; the payload immediately after its table, in the same read-only contribution.
(define (read-codeview [image : (& (__tl_dyn-array u8))] [size : i64]) : PayloadOffset
  (when
    (< (array-length image) layout.table)
    (return (Err "short debug directory image")))
  (let
    [sections (layout.spans)]
    [entry (le.read-u32 image (+ layout.optional 16))]
    (try (verify.read-layout! image entry (&mut sections)))
    (let
      [ro (& (array-ref sections input.rodata))]
      [rva (le.read-u32 image (+ layout.optional 112 (* layout.debug-slot 8)))]
      [at (verify.file-at ro rva)]
      (unless
        (and
          (> size 0)
          (<= size (- input.max-bytes entry-size))
          (= (% rva 4) 0)
          (verify.directory? image layout.debug-slot rva entry-size)
          (verify.contains? ro rva (+ entry-size size))
          (= (le.read-u64 image at) 0)
          (= (le.read-u32 image (+ at 8)) 0)
          (= (le.read-u32 image (+ at 12)) 2)
          (= (le.read-u32 image (+ at 16)) size)
          (= (le.read-u32 image (+ at 20)) (+ rva entry-size))
          (= (le.read-u32 image (+ at 24)) (+ at entry-size)))
        (return (Err "invalid PE CodeView debug directory")))
      (Ok (+ at entry-size)))))

(define (fill-codeview!
  [image : (&mut (__tl_dyn-array u8))]
  [g : (& g graph.Graph)]
  [p : (& p layout.Plan)]
  [claim : (& Claim)]
  [payload : (& (__tl_dyn-array u8))]
  [dirs : (&mut layout.Directories)]) : graph.Status
  (unless
    (and
      (> claim.section 0)
      (< claim.section g.sections.len)
      (>= (array-length image) layout.table))
    (return (Err "invalid debug directory contribution")))
  (let
    [owner : (& g graph.LinkSection)
      (& (array-ref g.sections.slots claim.section))]
    [ro : (& p layout.Span) (& (array-ref p.sections input.rodata))]
    [rva (layout.contribution-rva g p claim.section)]
    [at (+ ro.file owner.offset)]
    [size (array-length payload)]
    [sections (layout.spans)]
    (try
      (verify.read-layout!
        image
        (le.read-u32 image (+ layout.optional 16))
        (&mut sections)))
    (unless
      (and
        (graph.section-live? g owner)
        (= owner.class input.rodata)
        (string.eq (& owner.name) (& contribution-name))
        (= owner.size (+ entry-size size))
        (= owner.alignment 4)
        (= (% rva 4) 0)
        (= ro.file (array-ref sections input.rodata).file)
        (= ro.rva (array-ref sections input.rodata).rva)
        (= ro.size (array-ref sections input.rodata).size)
        (verify.contains? ro rva owner.size)
        (reader.range-present? (array-length image) at owner.size)
        (verify.directory? image layout.debug-slot 0 0))
      (return (Err "invalid debug directory placement")))
    (try (layout.claim! dirs layout.debug-slot rva entry-size))
    (layout.directory! image layout.debug-slot rva entry-size)
    (le.set-u32! image (+ at 12) 2)
    (le.set-u32! image (+ at 16) size)
    (le.set-u32! image (+ at 20) (+ rva entry-size))
    (le.set-u32! image (+ at 24) (+ at entry-size))
    (bytes.byte-buf-builder-copy-array-range-into
      image
      (+ at entry-size)
      payload
      0
      size)
    (Ok)))