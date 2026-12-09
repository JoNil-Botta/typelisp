(import stdlib.arena)

;; Record anchors while parsing. Relaxation fixes their byte offsets before
;; UNWIND_INFO and RUNTIME_FUNCTION rows are appended to their sections.
(import compiler_linux_asm_directives as dir)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_symbols as sym)
(import compiler_x64_encode_operands as op)
(import stdlib.byte_buf_core as buf)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.vector)

(defstruct Action
  (at sym.Position)
  (opcode i64)
  (operand i64)
  (extra i64))

(import (vector.vector Action core) as actions)

(defstruct Procedure
  (symbol i64)
  (start sym.Position)
  (prologue sym.Position)
  (end sym.Position)
  (frame i64)
  (first i64)
  (count i64)
  (slots i64)
  (xdata i64)
  (pdata i64))

(import (vector.vector Procedure core) as procedures)

(defstruct Unwind
  (procedures procedures.Vec)
  (actions actions.Vec)
  (active bool))

(define (new) : Unwind
  (Unwind (procedures.new) (actions.new) false))

(define (metadata!
  [image : (&mut img asm.Image)]
  [name : (& str)]
  [group : i64]) : asm.Status
  (try
    (asm.select-section!
      image
      name
      1
      0
      (if (< group 0)
        0
        5)
      group
      ""))
  (let
    [section : (&mut img asm.Section)
      (&mut (array-ref image.items.slots image.current))]
    (when (< section.alignment 4) (set! section.alignment 4)))
  (Ok unit))

(define (push-proc!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [symbol-id : i64]) : asm.Status
  (when state.active (return (Err "nested .seh_proc")))
  (let
    [section image.current]
    [at (asm.current-position image)]
    (when
      (or
        (< symbol-id 0)
        (>= symbol-id image.table.entries.len)
        (= 0 (bit-and (array-ref image.items.slots section).flags 4)))
      (return (Err "invalid .seh_proc")))
    (procedures.push-ref!
      (&mut state.procedures)
      (Procedure
        symbol-id
        at
        (sym.Position -1 0 0)
        at
        0
        state.actions.len
        0
        0
        -1
        -1))
    (set! state.active true)
    (Ok unit)))

(define (push-endproc! [state : (&mut u Unwind)] [image : (&mut img asm.Image)]) : asm.Status
  (unless state.active (return (Err "unwind directive outside procedure")))
  (let
    [section image.current]
    [at (asm.current-position image)]
    [p : (&mut u Procedure)
      (&mut (array-ref state.procedures.slots (- state.procedures.len 1)))]
    (when
      (!= section p.start.section)
      (return (Err "unwind directive in wrong section")))
    (let
      [group (array-ref image.items.slots section).group]
      (try (metadata! image ".xdata" group))
      (set! p.xdata image.current)
      (try (metadata! image ".pdata" group))
      (set! p.pdata image.current)
      (set! image.current section))
    (set! p.end at)
    (set! state.active false)
    (Ok unit)))

(define (push-endprologue! [state : (&mut u Unwind)] [image : (& asm.Image)]) : asm.Status
  (unless state.active (return (Err "unwind directive outside procedure")))
  (let
    [section image.current]
    [at (asm.current-position image)]
    [p : (&mut u Procedure)
      (&mut (array-ref state.procedures.slots (- state.procedures.len 1)))]
    (when
      (!= section p.start.section)
      (return (Err "unwind directive in wrong section")))
    (when
      (>= p.prologue.section 0)
      (return (Err "unwind action after prologue")))
    (set! p.prologue at)
    (Ok unit)))

(define (push-action!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [opcode : i64]
  [operand : i64]
  [extra : i64]) : asm.Status
  (unless state.active (return (Err "unwind directive outside procedure")))
  (let
    [section image.current]
    [at (asm.current-position image)]
    [p : (&mut u Procedure)
      (&mut (array-ref state.procedures.slots (- state.procedures.len 1)))]
    (when
      (!= section p.start.section)
      (return (Err "unwind directive in wrong section")))
    (when
      (>= p.prologue.section 0)
      (return (Err "unwind action after prologue")))
    (+= p.slots (+ 1 extra))
    (when (> p.slots 255) (return (Err "too many unwind codes")))
    (actions.push-ref! (&mut state.actions) (Action at opcode operand extra))
    (+= p.count 1)
    (Ok unit)))

(define (push-stackalloc!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [size : i64]) : asm.Status
  (unless
    (and (> size 0) (= (% size 8) 0) (<= size 0xffffffff))
    (return (Err "invalid SEH allocation")))
  (cond
    [(<= size 128)
      (push-action! state image (+ 2 (shl (- (/ size 8) 1) 4)) 0 0)]
    [(<= size 524280) (push-action! state image 1 (/ size 8) 1)]
    [else (push-action! state image 17 size 2)]))

(define (push-pushreg!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [reg : i64]) : asm.Status
  (unless (and (>= reg 0) (< reg 16)) (return (Err "invalid unwind register")))
  (push-action! state image (shl reg 4) 0 0))

(define (push-setframe!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [reg : i64]
  [offset : i64]) : asm.Status
  (unless state.active (return (Err "unwind directive outside procedure")))
  (let
    [idx (- state.procedures.len 1)]
    (unless
      (and
        (= (array-ref state.procedures.slots idx).frame 0)
        (> reg 0)
        (< reg 16)
        (>= offset 0)
        (<= offset 240)
        (= (% offset 16) 0))
      (return (Err "invalid SEH frame")))
    (try (push-action! state image 3 0 0))
    (set! (array-ref state.procedures.slots idx).frame (+ offset reg))
    (Ok unit)))

(define (push-save!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [reg : i64]
  [offset : i64]
  [xmm? : bool]) : asm.Status
  (let
    [scale : i64
      (if xmm?
        16
        8)]
    [base-op : i64
      (if xmm?
        8
        4)]
    (unless
      (and (>= reg 0) (< reg 16))
      (return (Err "invalid unwind register")))
    (unless
      (and (>= offset 0) (<= offset 0xffffffff) (= (% offset scale) 0))
      (return (Err "invalid unwind save offset")))
    (let
      [opcode (+ (shl reg 4) base-op)]
      (if (<= (/ offset scale) 65535)
        (push-action! state image opcode (/ offset scale) 1)
        (push-action! state image (+ opcode 1) offset 2)))))

(define (push-savereg!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [reg : i64]
  [offset : i64]) : asm.Status
  (push-save! state image reg offset false))

(define (push-savexmm!
  [state : (&mut u Unwind)]
  [image : (& asm.Image)]
  [reg : i64]
  [offset : i64]) : asm.Status
  (push-save! state image reg offset true))

(define (record!
  [state : (&mut u Unwind)]
  [image : (&mut img asm.Image)]
  [word : (& str)]
  [args : (& str)]
  [scratch : arena.Arena]) : asm.Status
  (when
    (string.eq word ".seh_proc")
    (let
      [id (sym.named! (&mut image.table) args)]
      (return (push-proc! state image id))))
  (when
    (string.eq word ".seh_endproc")
    (unless
      (string.eq args "")
      (return (Err "unexpected .seh_endproc operand")))
    (return (push-endproc! state image)))
  (when
    (string.eq word ".seh_endprologue")
    (unless
      (string.eq args "")
      (return (Err "unexpected .seh_endprologue operand")))
    (return (push-endprologue! state image)))
  (let
    [i : i64 0]
    [first (in-arena scratch (dir.argument args (&mut i)))]
    (cond
      [(string.eq word ".seh_stackalloc")
        (let
          [n (try (dir.number (& first)))]
          (when
            (<= i (string.string-length args))
            (return (Err "extra unwind operand")))
          (push-stackalloc! state image n))]
      [else
        (let
          [reg (in-arena scratch (op.register (& first)))]
          (unless
            (and
              (>= reg.number 0)
              (< reg.number 16)
              (=
                reg.width
                (if (string.eq word ".seh_savexmm")
                  16
                  8)))
            (return (Err "invalid unwind register")))
          (if (string.eq word ".seh_pushreg")
            (begin
              (when
                (<= i (string.string-length args))
                (return (Err "extra unwind operand")))
              (push-pushreg! state image reg.number))
            (let
              [n
                (try
                  (dir.number
                    (& (in-arena scratch (dir.argument args (&mut i))))))]
              (when
                (<= i (string.string-length args))
                (return (Err "extra unwind operand")))
              (cond
                [(string.eq word ".seh_setframe")
                  (push-setframe! state image reg.number n)]
                [(string.eq word ".seh_savereg")
                  (push-savereg! state image reg.number n)]
                [(string.eq word ".seh_savexmm")
                  (push-savexmm! state image reg.number n)]
                [else (Err "unknown SEH action")]))))])))

(define (address [image : (& asm.Image)] [p : (& sym.Position)]) : i64
  (asm.label-address (& (array-ref image.items.slots p.section)) p))

(define (pad4! [out : (&mut buf.ByteBufBuilder)]) : unit
  (asm.emit-le! out 0 (% (- 4 (% out.len 4)) 4)))

(define (rva!
  [s : (&mut asm.Section)]
  [out : (&mut buf.ByteBufBuilder)]
  [target : i64]
  [offset : i64]) : unit
  (asm.add-rela! s out.len (SectionAddress target) 3 offset)
  (asm.emit-le! out 0 4))

(define (generate!
  [state : (& u Unwind)]
  [image : (&mut img asm.Image)]
  [raw : (&mut bytes (__tl_dyn-array buf.ByteBufBuilder))]) : asm.Status
  (for [i (iterator.range 0 state.procedures.len)]
    (let
      [p : (& u Procedure) (& (array-ref state.procedures.slots i))]
      [start (address image (& p.start))]
      [end (address image (& p.end))]
      [decl : (& img sym.Position)
        (& (array-ref image.table.entries.slots p.symbol).position)]
      [size
        (if (< p.prologue.section 0)
          0
          (- (address image (& p.prologue)) start))]
      (unless
        (and
          (= decl.section p.start.section)
          (= (address image decl) start)
          (<= size 255))
        (return (Err "invalid SEH procedure bounds")))
      (pad4! (&mut (array-ref (deref raw) p.xdata)))
      (let
        [record (array-ref (deref raw) p.xdata).len]
        [pdata : (&mut bytes buf.ByteBufBuilder)
          (&mut (array-ref (deref raw) p.pdata))]
        [s : (&mut img asm.Section)
          (&mut (array-ref image.items.slots p.pdata))]
        (pad4! pdata)
        (rva! s pdata p.start.section start)
        (rva! s pdata p.start.section end)
        (rva! s pdata p.xdata record)
        (set! s.size pdata.len))
      (let
        [x : (&mut bytes buf.ByteBufBuilder)
          (&mut (array-ref (deref raw) p.xdata))]
        (asm.emit-le! x 1 1)
        (asm.emit-le! x size 1)
        (asm.emit-le! x p.slots 1)
        (asm.emit-le! x p.frame 1)
        (for [j (iterator.range 0 p.count)]
          (let
            [a : (& u Action)
              (&
                (array-ref state.actions.slots (- (+ p.first p.count) (+ j 1))))]
            [offset (- (address image (& a.at)) start)]
            (when (> offset 255) (return (Err "SEH action offset exceeds 255")))
            (asm.emit-le! x offset 1)
            (asm.emit-le! x a.opcode 1)
            (asm.emit-le! x a.operand (* 2 a.extra))))
        (when (= p.slots 0) (asm.emit-le! x 0 4))
        (pad4! x)
        (set! (array-ref image.items.slots p.xdata).size x.len))))
  (Ok unit))