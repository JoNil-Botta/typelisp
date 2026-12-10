;; Independent validation of a serialized Linux x86-64 ELF final image
;; (#7447). The image is reparsed from its bytes by the small bounded decoder
;; below; nothing here imports the planners or serializers that built it, so a
;; shared layout bug cannot validate itself. The caller's typed Policy says
;; what the image must be (output kind, interpreter, DT_NEEDED, runpath, RELRO
;; and NOW); every independent failure comes back as a typed Diagnostic in
;; header/table order, capped at `max-diagnostics`.
;;
;; Program headers may intentionally share bytes (PT_NOTE inside a read-only
;; PT_LOAD), so the rule is containment with one file-to-memory delta, not
;; "no overlap". W^X is checked per page over every PT_LOAD declaration, and
;; RELRO is the interval glibc actually protects:
;; [floor(start), floor(start + memsz)) in pages.
;;
;; A dynamically linked image (a shared object, or one with an interpreter)
;; whose sections include an allocated `.eh_frame` must carry
;; PT_GNU_EH_FRAME, read-only, over a well-formed `.eh_frame_hdr` with a
;; sorted search table; PT_TLS must be aligned; and when the image has RELRO,
;; `.data.rel.ro*` sections must lie inside its interval.
(import stdlib.byte_le as le)
(import stdlib.byte_reader as reader)
(import stdlib.eq)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(defenum Kind
  ;; ET_EXEC with an executable entry.
  (Exec)
  ;; ET_DYN with an executable entry (PIE or static PIE).
  (Pie)
  ;; ET_DYN shared object; no entry requirement.
  (Shared))

(defenum Runpath
  ;; Neither DT_RUNPATH nor DT_RPATH may appear.
  (NoRunpath)
  ;; DT_RUNPATH must equal this value exactly.
  (ExactRunpath String)
  ;; Every `:`-separated DT_RUNPATH entry must be `$ORIGIN` or `$ORIGIN/...`.
  (OriginOnly))

(defstruct Policy
  (kind Kind)
  ;; The exact PT_INTERP path without its NUL; "" means no PT_INTERP.
  (interp String)
  ;; The exact DT_NEEDED names in order. A TypeLisp-only image has an empty
  ;; interp and no needed names, so neither PT_INTERP nor DT_NEEDED.
  (needed (__tl_dyn-array String))
  (runpath Runpath)
  ;; A non-empty glibc-effective RELRO interval covering PT_DYNAMIC.
  (relro-required bool)
  ;; Exactly whether DT_BIND_NOW/DF_BIND_NOW/DF_1_NOW is declared.
  (now-required bool))

;; Caps applied before any allocation or iteration that depends on input.
(defstruct Limits
  (image i64)
  (headers i64)
  (sections i64)
  (dynamic i64)
  (relocations i64))

(define (default-limits) : Limits
  (Limits 1073741824 64 1024 4096 1048576))

(defenum Reason
  ;; File header and tables.
  (TooLarge)
  (Truncated)
  (BadIdent)
  (BadMachine)
  (TypeMismatch)
  (BadHeaderSize)
  (ExtendedNumbering)
  (TooManyHeaders)
  (TableOutside)
  (BadShstrndx)
  ;; Program headers and mappings.
  (AddressOverflow)
  (SegmentOutsideFile)
  (FileExceedsMemory)
  (NoLoad)
  (BadLoadAlignment)
  (LoadIncongruent)
  (LoadOrder)
  (LoadOverlap)
  (ContradictoryMapping)
  (WritableExecutable)
  (EntryNotExecutable)
  (EscapesLoad)
  (DuplicateHeader)
  (PhdrMismatch)
  (InterpAfterLoad)
  (InterpUnterminated)
  (InterpMismatch)
  (StackMissing)
  (StackExecutable)
  (NoteMalformed)
  (RelroMissing)
  (RelroNotWritable)
  (RelroCoverage)
  ;; Unwind and TLS segments.
  (EhFrameHdrMissing)
  (EhFrameHdrPlacement)
  (EhFrameHdrMalformed)
  (TlsMisaligned)
  (RelroDataUncovered)
  ;; Dynamic section and relocations.
  (DynamicMissing)
  (DynamicNotWritable)
  (DynamicMalformed)
  (DynamicSectionMismatch)
  (TextRel)
  (UnknownFlags)
  (NowMismatch)
  (StringTableInvalid)
  (NeededMismatch)
  (RunpathMismatch)
  (RpathPresent)
  (RelrUnsupported)
  (RelocTableMalformed)
  (TooManyRelocations)
  (RelocTargetNotWritable)
  (LazySlotUnprotected)
  (LazySlotReadOnly)
  ;; DT_RELACOUNT exceeds .rela.dyn or names a row other than RELATIVE.
  (RelaCountMismatch)
  ;; Section headers.
  (SectionOutsideFile)
  (SectionOverlap)
  (SectionOutsideLoad))

(eq.gen Reason)

(import (eq.eq Reason) as reason_eq)

;; `index` names the row in the table the reason belongs to (program header,
;; dynamic entry, relocation, section or DT_NEEDED position), -1 for the file
;; header; `value` is the offending field. Neither carries input payload text.
(defstruct Diagnostic
  (reason Reason)
  (index i64)
  (value i64))

(define max-diagnostics : i64
  64)

(defstruct Report
  (items (__tl_dyn-array Diagnostic))
  (count i64)
  (truncated bool))

(define page : i64
  4096)
(define max-address : i64
  140737488355328)
(define pt-load : i64
  1)
(define pt-dynamic : i64
  2)
(define pt-interp : i64
  3)
(define pt-note : i64
  4)
(define pt-phdr : i64
  6)
(define pt-tls : i64
  7)
(define pt-gnu-eh-frame : i64
  1685382480)
(define pt-gnu-stack : i64
  1685382481)
(define pt-gnu-relro : i64
  1685382482)
(define pt-gnu-property : i64
  1685382483)
(define pt-gnu-sframe : i64
  1685382484)
(define pf-x : i64
  1)
(define pf-w : i64
  2)

(defstruct Segment
  (kind i64)
  (flags i64)
  (offset i64)
  (vaddr i64)
  (filesz i64)
  (memsz i64)
  (align i64)
  ;; Bounded and inside the file; only sane segments take part in mapping.
  (sane bool))

(define (fail!
  [out : (&mut Report)]
  [reason : Reason]
  [index : i64]
  [value : i64]) : unit
  (if (< out.count max-diagnostics)
    (begin
      (set! (array-ref out.items out.count) (Diagnostic reason index value))
      (set! out.count (+ out.count 1)))
    (set! out.truncated true))
  unit)

(define (accepted? [report : (& Report)]) : bool
  (and (= report.count 0) (not report.truncated)))

(define (has? [report : (& Report)] [reason : Reason]) : bool
  (for [i (iterator.range 0 report.count)]
    (when
      (reason_eq.eq? (& (array-ref report.items i).reason) (& reason))
      (return true)))
  false)

(define (floor-page [x : i64]) : i64
  (* (/ x page) page))

(define (ceil-page [x : i64]) : i64
  (floor-page (+ x (- page 1))))

(define (round-up [x : i64] [a : i64]) : i64
  (* (/ (+ x (- a 1)) a) a))

(define (power-of-two? [x : i64]) : bool
  (and (> x 0) (= (bit-and x (- x 1)) 0)))

(define (flag? [s : Segment] [bit : i64]) : bool
  (!= (bit-and s.flags bit) 0))

(define (memory-in? [s : Segment] [start : i64] [size : i64]) : bool
  (and
    (>= start s.vaddr)
    (>= size 0)
    (<= start max-address)
    (<= size (- (+ s.vaddr s.memsz) start))))

(define (initialized-in? [s : Segment] [start : i64] [size : i64]) : bool
  (and
    (>= start s.vaddr)
    (>= size 0)
    (<= start max-address)
    (<= size (- (+ s.vaddr s.filesz) start))))

(define (load? [s : Segment]) : bool
  (and s.sane (= s.kind pt-load)))

;; The file offset of initialized virtual bytes [start, start+size) inside one
;; PT_LOAD, or -1.
(define (file-offset
  [segs : (& (__tl_dyn-array Segment))]
  [start : i64]
  [size : i64]) : i64
  (for [i (iterator.range 0 (array-length segs))]
    (let
      [s : Segment (array-ref segs i)]
      (when
        (and (load? s) (initialized-in? s start size))
        (return (+ s.offset (- start s.vaddr))))))
  -1)

;; 0 when a PT_LOAD holds the header's memory and, for file-backed bytes, the
;; same initialized bytes at the same delta; 2 when a load holds the memory
;; through a different file mapping; 1 when no load holds it.
(define (placement
  [segs : (& (__tl_dyn-array Segment))]
  [s : Segment]
  [size : i64]) : i64
  (let
    [result : i64 1]
    (for [i (iterator.range 0 (array-length segs))]
      (let
        [l : Segment (array-ref segs i)]
        (when
          (and (load? l) (memory-in? l s.vaddr size))
          (if (or
            (= s.filesz 0)
            (and
              (= (- s.vaddr s.offset) (- l.vaddr l.offset))
              (initialized-in? l s.vaddr s.filesz)))
            (return 0)
            (set! result 2)))))
    result))

;; Length of the NUL-terminated string at `at` before `limit`, or -1.
(define (c-string-length
  [image : (& (__tl_dyn-array u8))]
  [at : i64]
  [limit : i64]) : i64
  (for [i (iterator.range at limit)]
    (when (= (le.byte-le-at image i) 0) (return (- i at))))
  -1)

;; The NUL-terminated string at `at` (before `limit`) is exactly `name`;
;; reads at most the name's length plus one byte.
(define (name-at?
  [image : (& (__tl_dyn-array u8))]
  [at : i64]
  [limit : i64]
  [name : (& str)]) : bool
  (let
    [len : i64 (string-length name)]
    (and
      (>= at 0)
      (< (+ at len) limit)
      (text-at? image at len name)
      (= (le.byte-le-at image (+ at len)) 0))))

(define (text-at?
  [image : (& (__tl_dyn-array u8))]
  [at : i64]
  [len : i64]
  [text : (& str)]) : bool
  (unless (= len (string-length text)) (return false))
  (for [j (iterator.range 0 len)]
    (unless
      (= (le.byte-le-at image (+ at j)) (cast (string.char-at text j) : i64))
      (return false)))
  true)

;; Every `:`-separated entry of [at, at+len) is `$ORIGIN` or `$ORIGIN/...`.
(define (origin-only? [image : (& (__tl_dyn-array u8))] [at : i64] [len : i64]) : bool
  (let
    [start : i64 at]
    [end : i64 (+ at len)]
    (for [i (iterator.range at (+ end 1))]
      (when
        (or (= i end) (= (le.byte-le-at image i) 58))
        (unless
          (and
            (>= (- i start) 7)
            (text-at? image start 7 "$ORIGIN")
            (or (= (- i start) 7) (= (le.byte-le-at image (+ start 7)) 47)))
          (return false))
        (set! start (+ i 1))))
    true))

(define (read-segment [image : (& (__tl_dyn-array u8))] [at : i64]) : Segment
  (Segment
    (le.read-u32 image at)
    (le.read-u32 image (+ at 4))
    (le.read-u64 image (+ at 8))
    (le.read-u64 image (+ at 16))
    (le.read-u64 image (+ at 32))
    (le.read-u64 image (+ at 40))
    (le.read-u64 image (+ at 48))
    false))

(define (check-segment-bounds!
  [segs : (&mut (__tl_dyn-array Segment))]
  [n : i64]
  [out : (&mut Report)]) : unit
  (for [i (iterator.range 0 (array-length segs))]
    (let
      [s : Segment (array-ref segs i)]
      (cond
        [(or
            (< s.vaddr 0)
            (< s.memsz 0)
            (< s.align 0)
            (> s.vaddr max-address)
            (> s.memsz (- max-address s.vaddr)))
          (fail! out (AddressOverflow) i s.vaddr)]
        [(not (reader.range-present? n s.offset s.filesz))
          (fail! out (SegmentOutsideFile) i s.offset)]
        [(> s.filesz s.memsz) (fail! out (FileExceedsMemory) i s.filesz)]
        [else (set! (array-ref segs i).sane true)])))
  unit)

(define (pages-overlap? [a : Segment] [b : Segment]) : bool
  (and
    (> a.memsz 0)
    (> b.memsz 0)
    (< (floor-page a.vaddr) (ceil-page (+ b.vaddr b.memsz)))
    (< (floor-page b.vaddr) (ceil-page (+ a.vaddr a.memsz)))))

(define (check-loads!
  [segs : (& (__tl_dyn-array Segment))]
  [out : (&mut Report)]) : unit
  (let
    [prev : i64 -1]
    [loads : i64 0]
    (for [i (iterator.range 0 (array-length segs))]
      (let
        [s : Segment (array-ref segs i)]
        (when (= s.kind pt-load) (set! loads (+ loads 1)))
        (when
          (load? s)
          (cond
            [(or (< s.align page) (not (power-of-two? s.align)))
              (fail! out (BadLoadAlignment) i s.align)]
            [(!= (% s.vaddr s.align) (% s.offset s.align))
              (fail! out (LoadIncongruent) i s.vaddr)]
            [else unit])
          (when
            (and (flag? s pf-w) (flag? s pf-x))
            (fail! out (WritableExecutable) i s.flags))
          (when
            (>= prev 0)
            (let
              [p : Segment (array-ref segs prev)]
              (cond
                [(<= s.vaddr p.vaddr) (fail! out (LoadOrder) i s.vaddr)]
                [(< s.vaddr (+ p.vaddr p.memsz))
                  (fail! out (LoadOverlap) i s.vaddr)]
                [else unit])))
          ;; Pages shared with an earlier load: one file page per virtual page,
          ;; no zero-filled tail under later bytes and the same p_flags, since
          ;; the later MAP_FIXED mapping decides the whole page; never W with X.
          (for [j (iterator.range 0 i)]
            (let
              [p : Segment (array-ref segs j)]
              (when
                (and (load? p) (pages-overlap? p s))
                (when
                  (or
                    (!= (- p.vaddr p.offset) (- s.vaddr s.offset))
                    (> p.memsz p.filesz)
                    (!= p.flags s.flags))
                  (fail! out (ContradictoryMapping) i s.vaddr))
                (when
                  (or
                    (and (flag? p pf-w) (flag? s pf-x))
                    (and (flag? p pf-x) (flag? s pf-w)))
                  (fail! out (WritableExecutable) i s.vaddr)))))
          (set! prev i))))
    (when (= loads 0) (fail! out (NoLoad) -1 0)))
  unit)

(define (check-entry!
  [segs : (& (__tl_dyn-array Segment))]
  [entry : i64]
  [out : (&mut Report)]) : unit
  (for [i (iterator.range 0 (array-length segs))]
    (let
      [s : Segment (array-ref segs i)]
      (when
        (and (load? s) (flag? s pf-x) (initialized-in? s entry 1))
        (return unit))))
  (fail! out (EntryNotExecutable) -1 entry))

;; Notes tile the segment exactly at 4-byte (or 8-byte) granularity.
(define (check-notes!
  [image : (& (__tl_dyn-array u8))]
  [s : Segment]
  [index : i64]
  [out : (&mut Report)]) : unit
  (let
    [a : i64
      (if (= s.align 8)
        8
        4)]
    [at : i64 s.offset]
    [end : i64 (+ s.offset s.filesz)]
    (while (< at end)
      (unless
        (reader.range-present? end at 12)
        (fail! out (NoteMalformed) index at)
        (return unit))
      (let
        [name : i64 (le.read-u32 image at)]
        [desc : i64 (le.read-u32 image (+ at 4))]
        ;; The descriptor and the next note start at `a`-aligned offsets
        ;; from the segment start.
        [body : i64 (round-up (- (+ at (+ 12 name)) s.offset) a)]
        [next : i64 (+ s.offset (round-up (+ body desc) a))]
        (when (> next end) (fail! out (NoteMalformed) index at) (return unit))
        (set! at next))))
  unit)

(define (check-interp!
  [image : (& (__tl_dyn-array u8))]
  [s : Segment]
  [index : i64]
  [policy : (& Policy)]
  [out : (&mut Report)]) : unit
  (let
    [len : i64 (c-string-length image s.offset (+ s.offset s.filesz))]
    (cond
      [(!= len (- s.filesz 1)) (fail! out (InterpUnterminated) index len)]
      [(not (text-at? image s.offset len (& policy.interp)))
        (fail! out (InterpMismatch) index len)]
      [else unit]))
  unit)

;; Facts about the program headers needed by the later passes.
(defstruct Supplement
  (dynamic i64)
  (relro i64)
  (eh-frame i64))

(define (read-s32 [image : (& (__tl_dyn-array u8))] [at : i64]) : i64
  (let
    [v : i64 (le.read-u32 image at)]
    (if (>= v 2147483648)
      (- v 4294967296)
      v)))

;; The `.eh_frame_hdr` under PT_GNU_EH_FRAME (version 1): when its table
;; encoding is DW_EH_PE_datarel|sdata4 with a udata4 count, the table fits the
;; segment and its initial locations strictly ascend, so a binary search over
;; it is sound. Other encodings carry no checked table.
(define (check-eh-frame-hdr!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [s : Segment]
  [i : i64]
  [out : (&mut Report)]) : unit
  (let
    [at : i64 (file-offset segs s.vaddr s.filesz)]
    (when
      (or (< at 0) (< s.filesz 4) (!= (le.byte-le-at image at) 1))
      (fail! out (EhFrameHdrMalformed) i s.vaddr)
      (return unit))
    (when
      (and
        (= (le.byte-le-at image (+ at 1)) 27)
        (= (le.byte-le-at image (+ at 2)) 3)
        (= (le.byte-le-at image (+ at 3)) 59))
      (let
        [count : i64
          (if (>= s.filesz 12)
            (le.read-u32 image (+ at 8))
            -1)]
        (when
          (or (< count 0) (> count (/ (- s.filesz 12) 8)))
          (fail! out (EhFrameHdrMalformed) i count)
          (return unit))
        (for [k (iterator.range 1 count)]
          (let
            [prior : i64 (read-s32 image (+ at (+ 12 (* (- k 1) 8))))]
            [next : i64 (read-s32 image (+ at (+ 12 (* k 8))))]
            (unless
              (< prior next)
              (fail! out (EhFrameHdrMalformed) i k)
              (return unit)))))))
  unit)

(define (check-supplementary!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [phoff : i64]
  [policy : (& Policy)]
  [out : (&mut Report)]) : Supplement
  (let
    [count : i64 (array-length segs)]
    [first-load : i64 count]
    [phdrs : i64 0]
    [interps : i64 0]
    [stacks : i64 0]
    [dynamic : i64 -1]
    [relro : i64 -1]
    [eh-frame : i64 -1]
    [tls : i64 -1]
    (for [i (iterator.range 0 count)]
      (when
        (and (= (array-ref segs i).kind pt-load) (= first-load count))
        (set! first-load i)))
    (for [i (iterator.range 0 count)]
      (let
        [s : Segment (array-ref segs i)]
        (when
          (= s.kind pt-gnu-stack)
          (set! stacks (+ stacks 1))
          (when (> stacks 1) (fail! out (DuplicateHeader) i s.kind))
          (when (flag? s pf-x) (fail! out (StackExecutable) i s.flags)))
        (when
          (and
            s.sane
            (or
              (= s.kind pt-phdr)
              (= s.kind pt-interp)
              (= s.kind pt-note)
              (= s.kind pt-dynamic)
              (= s.kind pt-tls)
              (= s.kind pt-gnu-eh-frame)
              (= s.kind pt-gnu-property)
              (= s.kind pt-gnu-sframe)
              (= s.kind pt-gnu-relro)))
          ;; PT_TLS memory is a per-thread template, not part of the load.
          (let
            [where : i64
              (placement
                segs
                s
                (if (= s.kind pt-tls)
                  s.filesz
                  s.memsz))]
            (cond
              [(= where 1) (fail! out (EscapesLoad) i s.vaddr)]
              [(= where 2) (fail! out (ContradictoryMapping) i s.vaddr)]
              [else unit])
            (cond
              [(= s.kind pt-phdr)
                (set! phdrs (+ phdrs 1))
                (cond
                  [(> phdrs 1) (fail! out (DuplicateHeader) i s.kind)]
                  [(or
                      (> i first-load)
                      (!= s.offset phoff)
                      (!= s.filesz (* count 56))
                      (!= s.memsz s.filesz))
                    (fail! out (PhdrMismatch) i s.offset)]
                  [else unit])]
              [(= s.kind pt-interp)
                (set! interps (+ interps 1))
                (cond
                  [(> interps 1) (fail! out (DuplicateHeader) i s.kind)]
                  [(> i first-load) (fail! out (InterpAfterLoad) i i)]
                  [(and (= where 0) (> s.filesz 0))
                    (check-interp! image s i policy out)]
                  [else (fail! out (InterpUnterminated) i 0)])]
              [(= s.kind pt-note)
                (when (= where 0) (check-notes! image s i out))]
              [(= s.kind pt-dynamic)
                (if (>= dynamic 0)
                  (fail! out (DuplicateHeader) i s.kind)
                  (set! dynamic i))]
              [(= s.kind pt-gnu-relro)
                (if (>= relro 0)
                  (fail! out (DuplicateHeader) i s.kind)
                  (set! relro i))]
              [(= s.kind pt-tls)
                (cond
                  [(>= tls 0) (fail! out (DuplicateHeader) i s.kind)]
                  [(or
                    (and (> s.align 1) (not (power-of-two? s.align)))
                    (and (> s.align 1) (!= (% s.vaddr s.align) 0)))
                    (set! tls i)
                    (fail! out (TlsMisaligned) i s.align)]
                  [else (set! tls i)])]
              [(= s.kind pt-gnu-eh-frame)
                (cond
                  [(>= eh-frame 0) (fail! out (DuplicateHeader) i s.kind)]
                  [(!= where 0) (set! eh-frame i)]
                  [(not (read-only-memory? segs s.vaddr s.memsz))
                    (set! eh-frame i)
                    (fail! out (EhFrameHdrPlacement) i s.vaddr)]
                  [else
                    (set! eh-frame i)
                    (check-eh-frame-hdr! image segs s i out)])]
              [else unit])))))
    (when (= stacks 0) (fail! out (StackMissing) -1 0))
    (when
      (and (= interps 0) (> (string-length (& policy.interp)) 0))
      (fail! out (InterpMismatch) -1 0))
    (Supplement dynamic relro eh-frame)))

;; Whether the PT_LOAD holding [start, start+size) is not writable.
(define (read-only-memory?
  [segs : (& (__tl_dyn-array Segment))]
  [start : i64]
  [size : i64]) : bool
  (for [i (iterator.range 0 (array-length segs))]
    (let
      [s : Segment (array-ref segs i)]
      (when
        (and (load? s) (memory-in? s start size))
        (return (not (flag? s pf-w))))))
  false)

;; Any PT_LOAD that holds the bytes, writable and not executable.
(define (writable-target?
  [segs : (& (__tl_dyn-array Segment))]
  [start : i64]
  [size : i64]) : bool
  (for [i (iterator.range 0 (array-length segs))]
    (let
      [s : Segment (array-ref segs i)]
      (when
        (and (load? s) (memory-in? s start size))
        (return (and (flag? s pf-w) (not (flag? s pf-x)))))))
  false)

;; The glibc-protected RELRO interval [lo, hi), proved writable and
;; non-executable during relocation. Returns (lo, hi), empty when absent.
(define (check-relro!
  [segs : (& (__tl_dyn-array Segment))]
  [facts : Supplement]
  [policy : (& Policy)]
  [out : (&mut Report)]) : (Tuple i64 i64)
  (when
    (< facts.relro 0)
    (when policy.relro-required (fail! out (RelroMissing) -1 0))
    (return (tuple 0 0)))
  (let
    [s : Segment (array-ref segs facts.relro)]
    [lo : i64 (floor-page s.vaddr)]
    [hi : i64 (floor-page (+ s.vaddr s.memsz))]
    (unless s.sane (return (tuple 0 0)))
    (when
      (<= hi lo)
      (when policy.relro-required (fail! out (RelroMissing) facts.relro hi))
      (return (tuple 0 0)))
    (let
      [covered : bool false]
      (for [i (iterator.range 0 (array-length segs))]
        (let
          [l : Segment (array-ref segs i)]
          (when
            (and
              (load? l)
              (flag? l pf-w)
              (not (flag? l pf-x))
              (>= lo (floor-page l.vaddr))
              (<= hi (ceil-page (+ l.vaddr l.memsz))))
            (set! covered true))))
      (unless covered (fail! out (RelroNotWritable) facts.relro lo)))
    (when
      (and policy.relro-required (>= facts.dynamic 0))
      (let
        [d : Segment (array-ref segs facts.dynamic)]
        (unless
          (and (>= d.vaddr lo) (<= (+ d.vaddr d.memsz) hi))
          (fail! out (RelroCoverage) facts.dynamic d.vaddr))))
    (tuple lo hi)))

;; True when bit `slot` of `seen` is set.
(define (bit? [seen : i64] [slot : i64]) : bool
  (!= (bit-and seen (shl 1 slot)) 0))

;; The file offset of string `offset` of a string table at file offset
;; `strings` of `strsz` bytes, or -1.
(define (string-at [strings : i64] [strsz : i64] [offset : i64]) : i64
  (if (or (< strings 0) (< offset 0) (>= offset strsz))
    -1
    (+ strings offset)))

;; Slots of the singleton dynamic tags tracked below, or -1.
(define slot-strtab : i64
  0)
(define slot-strsz : i64
  1)
(define slot-rela : i64
  2)
(define slot-relasz : i64
  3)
(define slot-relaent : i64
  4)
(define slot-jmprel : i64
  5)
(define slot-pltrelsz : i64
  6)
(define slot-pltrel : i64
  7)
(define slot-flags : i64
  8)
(define slot-flags-1 : i64
  9)
(define slot-runpath : i64
  10)
(define slot-symtab : i64
  11)
(define slot-syment : i64
  12)
(define slot-relacount : i64
  13)

(define (slot-of [tag : i64]) : i64
  (cond
    [(= tag 5) slot-strtab]
    [(= tag 10) slot-strsz]
    [(= tag 7) slot-rela]
    [(= tag 8) slot-relasz]
    [(= tag 9) slot-relaent]
    [(= tag 23) slot-jmprel]
    [(= tag 2) slot-pltrelsz]
    [(= tag 20) slot-pltrel]
    [(= tag 30) slot-flags]
    [(= tag 1879048187) slot-flags-1]
    [(= tag 29) slot-runpath]
    [(= tag 6) slot-symtab]
    [(= tag 11) slot-syment]
    [(= tag 1879048185) slot-relacount]
    [else -1]))

;; Bytes written by a supported x86-64 dynamic relocation type; 0 for
;; R_X86_64_NONE, -1 when unsupported. R_X86_64_COPY is sized by its symbol
;; (`check-copy!`).
(define (relocation-width [kind : i64]) : i64
  (cond
    [(= kind 0) 0]
    [(or
        (= kind 1)
        (= kind 6)
        (= kind 7)
        (= kind 8)
        (= kind 16)
        (= kind 17)
        (= kind 18)
        (= kind 37))
      8]
    [(or (= kind 10) (= kind 11)) 4]
    [else -1]))

(defstruct RelocationScope
  (lo i64)
  (hi i64)
  ;; 1: every JUMP_SLOT inside [lo, hi) (NOW); 2: every JUMP_SLOT outside
  ;; it, since lazy binding writes slots after RELRO is protected; 0: none.
  (slots i64)
  (budget i64)
  ;; DT_SYMTAB's address (-1 when absent), DT_SYMENT, and the largest
  ;; R_X86_64_COPY size accepted.
  (symtab i64)
  (syment i64)
  (copy-limit i64)
  ;; R_X86_64_COPY is an executable-only relocation: false for Shared.
  (copy-allowed bool))

;; R_X86_64_COPY writes its .dynsym symbol's st_size bytes. The symbol must
;; exist with a bounded nonzero size, and the copy must land in writable,
;; non-executable load memory outside the RELRO interval [lo, hi).
(define (check-copy!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [scope : (& RelocationScope)]
  [k : i64]
  [row : i64]
  [out : (&mut Report)]) : unit
  (let
    [target : i64 (le.read-u64 image row)]
    [symbol : i64 (bit-and (shr (le.read-u64 image (+ row 8)) 32) 4294967295)]
    [at : i64
      (if (and (>= scope.symtab 0) (= scope.syment 24) (> symbol 0))
        (file-offset segs (+ scope.symtab (* symbol 24)) 24)
        -1)]
    (when (< at 0) (fail! out (RelocTableMalformed) k symbol) (return unit))
    (let
      [size : i64 (le.read-u64 image (+ at 16))]
      (cond
        [(or (<= size 0) (> size scope.copy-limit))
          (fail! out (RelocTableMalformed) k size)]
        [(not (writable-target? segs target size))
          (fail! out (RelocTargetNotWritable) k target)]
        [(and (< target scope.hi) (> (+ target size) scope.lo))
          (fail! out (RelocTargetNotWritable) k target)]
        [else unit])))
  unit)

(define (check-relocations!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [address : i64]
  [size : i64]
  [scope : (&mut RelocationScope)]
  [out : (&mut Report)]) : unit
  (let
    [at : i64 (file-offset segs address size)]
    (when
      (or (< at 0) (!= (% size 24) 0))
      (fail! out (RelocTableMalformed) -1 address)
      (return unit))
    (when
      (> (/ size 24) scope.budget)
      (fail! out (TooManyRelocations) -1 (/ size 24))
      (set! scope.budget 0)
      (return unit))
    (set! scope.budget (- scope.budget (/ size 24)))
    (for [k (iterator.range 0 (/ size 24))]
      (let
        [row : i64 (+ at (* k 24))]
        [target : i64 (le.read-u64 image row)]
        [kind : i64 (bit-and (le.read-u64 image (+ row 8)) 4294967295)]
        [width : i64 (relocation-width kind)]
        (cond
          [(and (= kind 5) (not scope.copy-allowed))
            (fail! out (RelocTableMalformed) k kind)]
          [(= kind 5) (check-copy! image segs scope k row out)]
          [(< width 0) (fail! out (RelocTableMalformed) k kind)]
          [(= width 0) unit]
          [(not (writable-target? segs target width))
            (fail! out (RelocTargetNotWritable) k target)]
          [(and
              (= scope.slots 1)
              (= kind 7)
              (not (and (>= target scope.lo) (<= (+ target 8) scope.hi))))
            (fail! out (LazySlotUnprotected) k target)]
          [(and
              (= scope.slots 2)
              (= kind 7)
              (< target scope.hi)
              (> (+ target 8) scope.lo))
            (fail! out (LazySlotReadOnly) k target)]
          [else unit]))))
  unit)

;; glibc applies the first DT_RELACOUNT rows of DT_RELA as RELATIVE without
;; reading their type, so each of them must be one.
(define (check-relacount!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [address : i64]
  [size : i64]
  [count : i64]
  [out : (&mut Report)]) : unit
  (let
    [at : i64 (file-offset segs address size)]
    (when
      (or (< at 0) (< count 0) (> count (/ size 24)))
      (when (!= count 0) (fail! out (RelaCountMismatch) -1 count))
      (return unit))
    (for [k (iterator.range 0 count)]
      (unless
        (= (bit-and (le.read-u64 image (+ (+ at (* k 24)) 8)) 4294967295) 8)
        (fail! out (RelaCountMismatch) k count)
        (return unit))))
  unit)

(define (check-dynamic!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [facts : Supplement]
  [relro : (Tuple i64 i64)]
  [policy : (& Policy)]
  [limits : Limits]
  [out : (&mut Report)]) : unit
  (let
    [wanted : i64 (array-length (& policy.needed))]
    [needs : bool
      (or
        (> wanted 0)
        (> (string-length (& policy.interp)) 0)
        (match policy.kind
          [(Exec) false]
          [_ true]))]
    (when
      (< facts.dynamic 0)
      (when needs (fail! out (DynamicMissing) -1 0))
      (when (> wanted 0) (fail! out (NeededMismatch) -1 wanted))
      (when policy.now-required (fail! out (NowMismatch) -1 0))
      (return unit))
    (let
      [s : Segment (array-ref segs facts.dynamic)]
      (unless (and s.sane (= (placement segs s s.memsz) 0)) (return unit))
      (unless
        (writable-target? segs s.vaddr s.memsz)
        (fail! out (DynamicNotWritable) facts.dynamic s.vaddr))
      (when
        (!= (% s.filesz 16) 0)
        (fail! out (DynamicMalformed) facts.dynamic s.filesz)
        (return unit))
      (when
        (> (/ s.filesz 16) limits.dynamic)
        (fail! out (DynamicMalformed) facts.dynamic (/ s.filesz 16))
        (return unit))
      (let
        [rows : i64 (/ s.filesz 16)]
        [values : (Array i64 14) (make-array i64 14)]
        [seen : i64 0]
        [needed : (__tl_dyn-array i64) (__tl_make-array i64 rows)]
        [needed-count : i64 0]
        [terminated : bool false]
        [now : bool false]
        (for [k (iterator.range 0 rows)]
          (let
            [at : i64 (+ s.offset (* k 16))]
            [tag : i64 (le.read-u64 image at)]
            [value : i64 (le.read-u64 image (+ at 8))]
            [slot : i64 (slot-of tag)]
            (cond
              [terminated
                (when
                  (or (!= tag 0) (!= value 0))
                  (fail! out (DynamicMalformed) k tag))]
              [(= tag 0) (set! terminated true)]
              [(>= slot 0)
                (if (!= (bit-and seen (shl 1 slot)) 0)
                  (fail! out (DynamicMalformed) k tag)
                  (begin
                    (set! seen (bit-or seen (shl 1 slot)))
                    (set! (array-ref values slot) value)))]
              [(= tag 1)
                (set! (array-ref needed needed-count) value)
                (set! needed-count (+ needed-count 1))]
              [(= tag 22) (fail! out (TextRel) k tag)]
              [(= tag 24) (set! now true)]
              [(= tag 15) (fail! out (RpathPresent) k tag)]
              [(or (= tag 35) (= tag 36) (= tag 37))
                (fail! out (RelrUnsupported) k tag)]
              [(or (= tag 17) (= tag 18) (= tag 19))
                (fail! out (RelocTableMalformed) k tag)]
              [else unit])))
        (unless terminated (fail! out (DynamicMalformed) -1 rows))
        (let
          [flags : i64 (array-ref values slot-flags)]
          [flags-1 : i64 (array-ref values slot-flags-1)]
          (when (!= (bit-and flags 4) 0) (fail! out (TextRel) -1 flags))
          (when
            (!= (bit-and flags (bit-not 31)) 0)
            (fail! out (UnknownFlags) -1 flags))
          (when
            (!= (bit-and flags-1 (bit-not 268435455)) 0)
            (fail! out (UnknownFlags) -1 flags-1))
          (when
            (or (!= (bit-and flags 8) 0) (!= (bit-and flags-1 1) 0))
            (set! now true))
          (when
            (!= now policy.now-required)
            (fail!
              out
              (NowMismatch)
              -1
              (if now
                1
                0)))
          ;; Strings: DT_STRTAB/DT_STRSZ must translate to initialized bytes.
          (let
            [strtab : i64 (array-ref values slot-strtab)]
            [strsz : i64 (array-ref values slot-strsz)]
            [strings : i64
              (if (and
                (bit? seen slot-strtab)
                (bit? seen slot-strsz)
                (> strsz 0))
                (file-offset segs strtab strsz)
                -1)]
            (when
              (and
                (or
                  (bit? seen slot-strtab)
                  (bit? seen slot-strsz)
                  (> needed-count 0)
                  (bit? seen slot-runpath))
                (or
                  (< strings 0)
                  (!= (le.byte-le-at image (+ strings (- strsz 1))) 0)))
              (fail! out (StringTableInvalid) -1 strtab)
              (set! strings -1))
            (when
              (!= needed-count wanted)
              (fail! out (NeededMismatch) -1 needed-count))
            ;; Compare at most each policy name's length plus its NUL, so the
            ;; work is bounded by the policy, not by hostile string sizes.
            (for [k
              (iterator.range
                0
                (if (< needed-count wanted)
                  needed-count
                  wanted))]
              (let
                [at : i64 (string-at strings strsz (array-ref needed k))]
                (unless
                  (name-at?
                    image
                    at
                    (+ strings strsz)
                    (& (array-ref policy.needed k)))
                  (fail! out (NeededMismatch) k (array-ref needed k)))))
            (let
              [at : i64
                (if (bit? seen slot-runpath)
                  (string-at strings strsz (array-ref values slot-runpath))
                  -1)]
              [len : i64
                (if (< at 0)
                  -1
                  (c-string-length image at (+ strings strsz)))]
              [present : bool (bit? seen slot-runpath)]
              [ok : bool
                (match (& policy.runpath)
                  [(NoRunpath) (not present)]
                  [(ExactRunpath text)
                    (and present (>= len 0) (text-at? image at len text))]
                  [(OriginOnly)
                    (or
                      (not present)
                      (and (>= len 0) (origin-only? image at len)))])]
              (unless ok (fail! out (RunpathMismatch) -1 at))))
          ;; Relocation tables: complete tuples, 24-byte RELA rows only.
          (let
            [scope : RelocationScope
              (RelocationScope
                (tuple-ref relro 0)
                (tuple-ref relro 1)
                (cond
                  [(and now policy.relro-required) 1]
                  [(and (not now) (< (tuple-ref relro 0) (tuple-ref relro 1)))
                    2]
                  [else 0])
                limits.relocations
                (if (bit? seen slot-symtab)
                  (array-ref values slot-symtab)
                  -1)
                (array-ref values slot-syment)
                limits.image
                (match policy.kind
                  [(Shared) false]
                  [_ true]))]
            (when
              (or
                (bit? seen slot-rela)
                (bit? seen slot-relasz)
                (bit? seen slot-relaent))
              (if (and
                (bit? seen slot-rela)
                (bit? seen slot-relasz)
                (bit? seen slot-relaent)
                (= (array-ref values slot-relaent) 24))
                (begin
                  (check-relocations!
                    image
                    segs
                    (array-ref values slot-rela)
                    (array-ref values slot-relasz)
                    (&mut scope)
                    out)
                  (check-relacount!
                    image
                    segs
                    (array-ref values slot-rela)
                    (array-ref values slot-relasz)
                    (if (bit? seen slot-relacount)
                      (array-ref values slot-relacount)
                      0)
                    out))
                (fail!
                  out
                  (RelocTableMalformed)
                  -1
                  (array-ref values slot-relaent))))
            (when
              (or
                (bit? seen slot-jmprel)
                (bit? seen slot-pltrelsz)
                (bit? seen slot-pltrel))
              (if (and
                (bit? seen slot-jmprel)
                (bit? seen slot-pltrelsz)
                (bit? seen slot-pltrel)
                (= (array-ref values slot-pltrel) 7))
                (check-relocations!
                  image
                  segs
                  (array-ref values slot-jmprel)
                  (array-ref values slot-pltrelsz)
                  (&mut scope)
                  out)
                (fail!
                  out
                  (RelocTableMalformed)
                  -1
                  (array-ref values slot-pltrel)))))))))
  unit)

(define (check-sections!
  [image : (& (__tl_dyn-array u8))]
  [segs : (& (__tl_dyn-array Segment))]
  [shoff : i64]
  [shnum : i64]
  [shstrndx : i64]
  [dynamic : i64]
  [unwind : bool]
  ;; The RELRO interval, and whether `.data.rel.ro*` must lie inside it.
  [relro : (Tuple i64 i64)]
  [relro-data : bool]
  [out : (&mut Report)]) : unit
  (let
    [n : i64 (array-length image)]
    [dynamic-sections : i64 0]
    [names-at : i64 -1]
    [names-end : i64 -1]
    (when
      (!= shstrndx 0)
      ;; Read the entry only once its index is inside the decoded table.
      (let
        [at : i64
          (+
            shoff
            (*
              (if (< shstrndx shnum)
                shstrndx
                0)
              64))]
        [offset : i64 (le.read-u64 image (+ at 24))]
        [size : i64 (le.read-u64 image (+ at 32))]
        (if (and
          (< shstrndx shnum)
          (= (le.read-u32 image (+ at 4)) 3)
          (> size 0)
          (reader.range-present? n offset size)
          (= (le.byte-le-at image (+ offset (- size 1))) 0))
          (begin
            (set! names-at offset)
            (set! names-end (+ offset size)))
          (fail! out (BadShstrndx) -1 shstrndx))))
    (for [i (iterator.range 1 shnum)]
      (let
        [at : i64 (+ shoff (* i 64))]
        [kind : i64 (le.read-u32 image (+ at 4))]
        [flags : i64 (le.read-u64 image (+ at 8))]
        [addr : i64 (le.read-u64 image (+ at 16))]
        [offset : i64 (le.read-u64 image (+ at 24))]
        [size : i64 (le.read-u64 image (+ at 32))]
        [file-backed : bool (and (!= kind 0) (!= kind 8))]
        (cond
          [(and file-backed (not (reader.range-present? n offset size)))
            (fail! out (SectionOutsideFile) i offset)]
          [(and
              (!= (bit-and flags 2) 0)
              (> size 0)
              (not (and (= kind 8) (!= (bit-and flags 1024) 0))))
            (let
              [held : bool false]
              (for [j (iterator.range 0 (array-length segs))]
                (let
                  [l : Segment (array-ref segs j)]
                  (when
                    (and
                      (load? l)
                      (memory-in? l addr size)
                      (or (= (bit-and flags 1) 0) (flag? l pf-w))
                      (or (= (bit-and flags 4) 0) (flag? l pf-x))
                      (or
                        (not file-backed)
                        (and
                          (= (- addr offset) (- l.vaddr l.offset))
                          (initialized-in? l addr size))))
                    (set! held true))))
              (unless held (fail! out (SectionOutsideLoad) i addr)))]
          [else unit])
        (when
          (and (>= names-at 0) (!= (bit-and flags 2) 0) (> size 0))
          (let
            [name : i64 (+ names-at (le.read-u32 image at))]
            (when
              (and unwind (name-at? image name names-end ".eh_frame"))
              (fail! out (EhFrameHdrMissing) i addr))
            (when
              (and
                relro-data
                (< (+ name 12) names-end)
                (text-at? image name 12 ".data.rel.ro")
                (or
                  (= (le.byte-le-at image (+ name 12)) 0)
                  (= (le.byte-le-at image (+ name 12)) 46))
                (not
                  (and
                    (>= addr (tuple-ref relro 0))
                    (<= (+ addr size) (tuple-ref relro 1)))))
              (fail! out (RelroDataUncovered) i addr))))
        (when
          (= kind 6)
          (set! dynamic-sections (+ dynamic-sections 1))
          (unless
            (and
              (= dynamic-sections 1)
              (>= dynamic 0)
              (= addr (array-ref segs dynamic).vaddr)
              (= size (array-ref segs dynamic).memsz))
            (fail! out (DynamicSectionMismatch) i addr)))
        ;; File extents of sections never overlap; SHT_NOBITS has none.
        (when
          (and file-backed (> size 0) (reader.range-present? n offset size))
          (for [j (iterator.range 1 i)]
            (let
              [other : i64 (+ shoff (* j 64))]
              [other-kind : i64 (le.read-u32 image (+ other 4))]
              [other-offset : i64 (le.read-u64 image (+ other 24))]
              [other-size : i64 (le.read-u64 image (+ other 32))]
              (when
                (and
                  (!= other-kind 0)
                  (!= other-kind 8)
                  (> other-size 0)
                  (reader.range-present? n other-offset other-size)
                  (< offset (+ other-offset other-size))
                  (< other-offset (+ offset size)))
                (fail! out (SectionOverlap) i offset)))))))
    (when
      (and (>= dynamic 0) (> shnum 0) (= dynamic-sections 0))
      (fail! out (DynamicSectionMismatch) -1 0)))
  unit)

(define (check-image!
  [image : (& (__tl_dyn-array u8))]
  [policy : (& Policy)]
  [limits : Limits]
  [out : (&mut Report)]) : unit
  (let
    [n : i64 (array-length image)]
    (when (> n limits.image) (fail! out (TooLarge) -1 n) (return unit))
    (when (< n 64) (fail! out (Truncated) -1 n) (return unit))
    (unless
      (and
        (= (le.read-u32 image 0) 1179403647)
        (= (le.byte-le-at image 4) 2)
        (= (le.byte-le-at image 5) 1)
        (= (le.byte-le-at image 6) 1)
        (or (= (le.byte-le-at image 7) 0) (= (le.byte-le-at image 7) 3))
        (= (le.read-u32 image 20) 1))
      (fail! out (BadIdent) -1 (le.read-u32 image 0))
      (return unit))
    (unless
      (= (le.read-u16 image 18) 62)
      (fail! out (BadMachine) -1 (le.read-u16 image 18))
      (return unit))
    (let
      [phoff : i64 (le.read-u64 image 32)]
      [shoff : i64 (le.read-u64 image 40)]
      [phnum : i64 (le.read-u16 image 56)]
      [shnum : i64 (le.read-u16 image 60)]
      [shstrndx : i64 (le.read-u16 image 62)]
      [kind : i64 (le.read-u16 image 16)]
      (unless
        (and
          (= (le.read-u16 image 52) 64)
          (= (le.read-u16 image 54) 56)
          (or
            (= (le.read-u16 image 58) 64)
            (and (= shnum 0) (= (le.read-u16 image 58) 0))))
        (fail! out (BadHeaderSize) -1 (le.read-u16 image 54))
        (return unit))
      (unless
        (=
          kind
          (match policy.kind
            [(Exec) 2]
            [_ 3]))
        (fail! out (TypeMismatch) -1 kind))
      (when
        (or (= phnum 65535) (= shstrndx 65535) (and (= shnum 0) (!= shoff 0)))
        (fail! out (ExtendedNumbering) -1 shnum)
        (return unit))
      (when
        (> phnum limits.headers)
        (fail! out (TooManyHeaders) -1 phnum)
        (return unit))
      (when
        (> shnum limits.sections)
        (fail! out (TooManyHeaders) -1 shnum)
        (return unit))
      (unless
        (and (reader.range-present? n phoff (* phnum 56)) (= (% phoff 8) 0))
        (fail! out (TableOutside) -1 phoff)
        (return unit))
      (unless
        (or
          (= shnum 0)
          (and (reader.range-present? n shoff (* shnum 64)) (= (% shoff 8) 0)))
        (fail! out (TableOutside) -1 shoff)
        (return unit))
      (let
        [segs : (__tl_dyn-array Segment) (__tl_make-array Segment phnum)]
        (for [i (iterator.range 0 phnum)]
          (set! (array-ref segs i) (read-segment image (+ phoff (* i 56)))))
        (check-segment-bounds! (&mut segs) n out)
        (check-loads! (& segs) out)
        (match policy.kind
          [(Shared) unit]
          [_ (check-entry! (& segs) (le.read-u64 image 24) out)])
        (let
          [facts : Supplement
            (check-supplementary! image (& segs) phoff policy out)]
          [relro : (Tuple i64 i64) (check-relro! (& segs) facts policy out)]
          (check-dynamic! image (& segs) facts relro policy limits out)
          (check-sections!
            image
            (& segs)
            shoff
            shnum
            shstrndx
            facts.dynamic
            ;; A dynamically linked image unwinds through PT_GNU_EH_FRAME;
            ;; a static one registers its frames itself.
            (and
              (< facts.eh-frame 0)
              (or
                (match policy.kind
                  [(Shared) true]
                  [_ false])
                (> (string-length (& policy.interp)) 0)))
            relro
            ;; Without RELRO (a profile may turn it off) nothing is protected.
            (or
              policy.relro-required
              (< (tuple-ref relro 0) (tuple-ref relro 1)))
            out)))))
  unit)

;: Validate complete final image bytes against `policy` with explicit caps.
(define (validate-limited
  [image : (& (__tl_dyn-array u8))]
  [policy : (& Policy)]
  [limits : Limits]) : Report
  (let
    [out : Report (Report (__tl_make-array Diagnostic max-diagnostics) 0 false)]
    (check-image! image policy limits (&mut out))
    out))

;: Validate complete final image bytes against `policy` under the default caps.
(define (validate [image : (& (__tl_dyn-array u8))] [policy : (& Policy)]) : Report
  (validate-limited image policy (default-limits)))

(define (reason-name [reason : (& Reason)]) : String
  (match reason
    [(TooLarge) "image exceeds the size cap"]
    [(Truncated) "image shorter than the ELF header"]
    [(BadIdent) "not an ELF64 little-endian v1 image"]
    [(BadMachine) "not an x86-64 image"]
    [(TypeMismatch) "ELF type differs from the output kind"]
    [(BadHeaderSize) "bad ELF header entry size"]
    [(ExtendedNumbering) "extended header numbering"]
    [(TooManyHeaders) "too many headers"]
    [(TableOutside) "header table outside the file"]
    [(BadShstrndx) "bad section name table"]
    [(AddressOverflow) "segment address overflow"]
    [(SegmentOutsideFile) "segment outside the file"]
    [(FileExceedsMemory) "segment p_filesz exceeds p_memsz"]
    [(NoLoad) "no PT_LOAD"]
    [(BadLoadAlignment) "bad PT_LOAD alignment"]
    [(LoadIncongruent) "PT_LOAD offset and address not congruent"]
    [(LoadOrder) "PT_LOAD addresses not ascending"]
    [(LoadOverlap) "PT_LOAD memory overlaps"]
    [(ContradictoryMapping) "contradictory file-to-memory mapping"]
    [(WritableExecutable) "writable and executable page"]
    [(EntryNotExecutable) "entry outside executable initialized bytes"]
    [(EscapesLoad) "program header outside every PT_LOAD"]
    [(DuplicateHeader) "duplicate program header"]
    [(PhdrMismatch) "PT_PHDR does not cover the program headers"]
    [(InterpAfterLoad) "PT_INTERP after a PT_LOAD"]
    [(InterpUnterminated) "PT_INTERP not NUL-terminated"]
    [(InterpMismatch) "interpreter differs from policy"]
    [(StackMissing) "no PT_GNU_STACK"]
    [(StackExecutable) "executable stack"]
    [(NoteMalformed) "malformed note"]
    [(RelroMissing) "missing RELRO"]
    [(RelroNotWritable) "RELRO outside writable non-executable memory"]
    [(RelroCoverage) "RELRO does not cover PT_DYNAMIC"]
    [(EhFrameHdrMissing) ".eh_frame without PT_GNU_EH_FRAME"]
    [(EhFrameHdrPlacement) "PT_GNU_EH_FRAME outside read-only load memory"]
    [(EhFrameHdrMalformed) "malformed .eh_frame_hdr"]
    [(TlsMisaligned) "PT_TLS alignment or address invalid"]
    [(RelroDataUncovered) ".data.rel.ro outside RELRO"]
    [(DynamicMissing) "missing PT_DYNAMIC"]
    [(DynamicNotWritable) "PT_DYNAMIC not writable"]
    [(DynamicMalformed) "malformed dynamic section"]
    [(DynamicSectionMismatch) "PT_DYNAMIC and .dynamic disagree"]
    [(TextRel) "text relocations declared"]
    [(UnknownFlags) "unknown dynamic flags"]
    [(NowMismatch) "BIND_NOW differs from policy"]
    [(StringTableInvalid) "invalid dynamic string table"]
    [(NeededMismatch) "DT_NEEDED differs from policy"]
    [(RunpathMismatch) "DT_RUNPATH differs from policy"]
    [(RpathPresent) "DT_RPATH present"]
    [(RelrUnsupported) "DT_RELR unsupported"]
    [(RelocTableMalformed) "malformed relocation table"]
    [(TooManyRelocations) "too many relocations"]
    [(RelocTargetNotWritable) "relocation target not writable data"]
    [(LazySlotUnprotected) "PLT slot outside RELRO under NOW"]
    [(LazySlotReadOnly) "lazy PLT slot inside RELRO"]
    [(RelaCountMismatch) "DT_RELACOUNT does not count leading RELATIVE rows"]
    [(SectionOutsideFile) "section outside the file"]
    [(SectionOverlap) "sections overlap in the file"]
    [(SectionOutsideLoad) "allocated section outside its PT_LOAD"]))

;: The first diagnostic as one bounded line; "" when the image was accepted.
(define (failure-text [report : (& Report)]) : String
  (if (= report.count 0)
    ""
    (let
      [d : Diagnostic (array-ref report.items 0)]
      (cat.str-cat
        "ELF image validation: "
        (reason-name (& d.reason))
        " (index "
        (string.int->string d.index)
        ", value "
        (string.int->string d.value)
        ")"))))