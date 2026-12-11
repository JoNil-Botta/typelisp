;; compiler_x64_mir_debug.tl - Direct DWARF and CodeView metadata for
;; MirObjectUnit: module-level records, and per-MIR-function line rows,
;; subprograms, call frames and backtrace-map rows, without text directives.
(import compiler_coff_asm_codeview as cv)
(import compiler_linux_asm_debug as dbg)
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_symbols as sym)
(import stdlib.arena)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String core) as paths)
(import (vector.vector i64 core) as ids)
(import (vector.vector dbg.DebugType core) as dbg_types)
(import (vector.vector dbg.DebugMember core) as dbg_members)
(import (vector.vector cv.Line core) as cv_lines)
(import (vector.vector cv.Function core) as cv_functions)

;; One committed MIR function's debug record (what the legacy optimized
;; emitter writes per function: `.loc`/`.cv_loc` rows, the `.cfi_*` frame and
;; the backtrace-map row). `function-id` (-1: none) names its CodeView function
;; and map row; `frame?` marks the Linux `push %rbp; mov %rsp, %rbp` prologue
;; whose call frame is described. Line rows are (instruction index, packed
;; `file << 40 | line << 16 | column`) pairs in the unit's `locs`.
(defstruct MirDebugFn
  (function-id i64)
  (bt-name String)
  (bt-path String)
  (line i64)
  (column i64)
  (frame? bool)
  (loc-start i64)
  (loc-count i64))

(import (vector.vector MirDebugFn core) as dbg_fns)

(defstruct MirDebugUnit
  (files paths.Vec)
  (dwarf-primary-file i64)
  (dwarf-types dbg_types.Vec)
  (dwarf-members dbg_members.Vec)
  (cv-stringtable bool)
  (cv-checksums bool)
  (cv-function-ids ids.Vec)
  (fns dbg_fns.Vec)
  (locs ids.Vec))

(defstruct MirDebugSinkData
  (home-arena i64)
  (unit MirDebugUnit))

(defstruct MirDebugSinkHandle
  (address i64))

(define (mir-debug-unit-empty) : MirDebugUnit
  (MirDebugUnit
    (paths.new)
    0
    (dbg_types.Vec (__tl_make-array dbg.DebugType 0) 0)
    (dbg_members.Vec (__tl_make-array dbg.DebugMember 0) 0)
    false
    false
    (ids.new)
    (dbg_fns.new)
    (ids.new)))

(define (mir-debug-sink-ptr [handle : MirDebugSinkHandle]) : (MutPtr
    MirDebugSinkData)
  (unsafe
    (int->ptr (cast handle.address : u64) : (MutPtr MirDebugSinkData))))

(define (mir-debug-sink-home-arena [ptr : (MutPtr MirDebugSinkData)]) : arena.Arena
  (unsafe
    (arena.from-raw-handle (deref ptr).home-arena)))

(define (mir-debug-sink-new [home : i64]) : MirDebugSinkHandle
  (let
    [cell : (__tl_dyn-array MirDebugSinkData)
      (__tl_make-array MirDebugSinkData 1)]
    (set! (array-ref cell 0) (MirDebugSinkData home (mir-debug-unit-empty)))
    (MirDebugSinkHandle
      (cast
        (unsafe
          (ptr->int (ptr-cast (__tl_array-data cell) : (Ptr MirDebugSinkData))))
        : i64))))

(define (mir-debug-sink-push-file!
  [handle : MirDebugSinkHandle]
  [path : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    [home : arena.Arena (mir-debug-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [files : paths.Vec (deref ptr).unit.files]
          (paths.push-ref! (&mut files) (string.copy path))
          (set! (deref ptr).unit.files files))))))

(define (mir-debug-sink-set-dwarf-primary-file!
  [handle : MirDebugSinkHandle]
  [file : i64]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    (unsafe
      (set! (deref ptr).unit.dwarf-primary-file file))))

(define (mir-debug-sink-push-dwarf-type!
  [handle : MirDebugSinkHandle]
  [tag : i64]
  [size : i64]
  [operand : i64]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    [home : arena.Arena (mir-debug-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [types : dbg_types.Vec (deref ptr).unit.dwarf-types]
          [first-member : i64 (deref ptr).unit.dwarf-members.len]
          (dbg_types.push-ref!
            (&mut types)
            (dbg.DebugType tag size operand (string.copy name) first-member 0))
          (set! (deref ptr).unit.dwarf-types types))))))

(define (mir-debug-sink-push-dwarf-member!
  [handle : MirDebugSinkHandle]
  [member-type : i64]
  [offset : i64]
  [name : (& str)]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    [home : arena.Arena (mir-debug-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [types : dbg_types.Vec (deref ptr).unit.dwarf-types]
          [members : dbg_members.Vec (deref ptr).unit.dwarf-members]
          [owner : i64 (- types.len 1)]
          (when
            (>= owner 0)
            (set!
              (array-ref types.slots owner).member-count
              (+ (array-ref types.slots owner).member-count 1)))
          (dbg_members.push-ref!
            (&mut members)
            (dbg.DebugMember member-type offset (string.copy name)))
          (set! (deref ptr).unit.dwarf-types types)
          (set! (deref ptr).unit.dwarf-members members))))))

(define (mir-debug-sink-set-cv-stringtable! [handle : MirDebugSinkHandle]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    (unsafe
      (set! (deref ptr).unit.cv-stringtable true))))

(define (mir-debug-sink-push-cv-function-id!
  [handle : MirDebugSinkHandle]
  [function-id : i64]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    [home : arena.Arena (mir-debug-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [function-ids : ids.Vec (deref ptr).unit.cv-function-ids]
          (ids.push-ref! (&mut function-ids) function-id)
          (set! (deref ptr).unit.cv-function-ids function-ids))))))

(define (mir-debug-sink-set-cv-checksums! [handle : MirDebugSinkHandle]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    (unsafe
      (set! (deref ptr).unit.cv-checksums true))))

;; Record one function's debug record; returns its index. Its line rows
;; follow with `mir-debug-sink-set-fn-locs!` once its instructions are final.
(define (mir-debug-sink-push-fn!
  [handle : MirDebugSinkHandle]
  [record : (& MirDebugFn)]) : i64
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    [home : arena.Arena (mir-debug-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [fns : dbg_fns.Vec (deref ptr).unit.fns]
          [index : i64 fns.len]
          (dbg_fns.push-ref!
            (&mut fns)
            (MirDebugFn
              record.function-id
              (string.copy (& record.bt-name))
              (string.copy (& record.bt-path))
              record.line
              record.column
              record.frame?
              0
              0))
          (set! (deref ptr).unit.fns fns)
          index)))))

;; Attach the flat (instruction index, location) pairs of function `index`.
(define (mir-debug-sink-set-fn-locs!
  [handle : MirDebugSinkHandle]
  [index : i64]
  [locs-in : (& ids.Vec)]) : unit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    [home : arena.Arena (mir-debug-sink-home-arena ptr)]
    (in-arena
      home
      (unsafe
        (let
          [fns : dbg_fns.Vec (deref ptr).unit.fns]
          [locs : ids.Vec (deref ptr).unit.locs]
          (set! (array-ref fns.slots index).loc-start (/ locs.len 2))
          (set! (array-ref fns.slots index).loc-count (/ locs-in.len 2))
          (for [i (iterator.range 0 locs-in.len)]
            (ids.push-ref! (&mut locs) (array-ref locs-in.slots i)))
          (set! (deref ptr).unit.fns fns)
          (set! (deref ptr).unit.locs locs))))))

(define (mir-debug-sink-finish [handle : MirDebugSinkHandle]) : MirDebugUnit
  (let
    [ptr : (MutPtr MirDebugSinkData) (mir-debug-sink-ptr handle)]
    (unsafe
      (let
        [unit-out : MirDebugUnit (deref ptr).unit]
        (set! (deref ptr).unit (mir-debug-unit-empty))
        unit-out))))

(define (apply-pre-parse-linux!
  [debug : (&mut dbg.Debug)]
  [unit-in : (& u MirDebugUnit)]) : asm.Status
  (for [i (iterator.range 0 unit-in.files.len)]
    (paths.push-ref!
      (&mut debug.paths)
      (string.copy (& (array-ref unit-in.files.slots i)))))
  (when
    (!= unit-in.dwarf-primary-file 0)
    (unless
      (and
        (= debug.primary-file 0)
        (> unit-in.dwarf-primary-file 0)
        (<= unit-in.dwarf-primary-file debug.paths.len))
      (return (Err "invalid DWARF primary file")))
    (set! debug.primary-file unit-in.dwarf-primary-file))
  (for [i (iterator.range 0 unit-in.dwarf-types.len)]
    (let
      [ty : (& u dbg.DebugType) (& (array-ref unit-in.dwarf-types.slots i))]
      (unless
        (and
          (> debug.primary-file 0)
          (not debug.in-function)
          (>= ty.size 0)
          (cond
            [(= ty.tag 0)
              (and
                (>= ty.operand 0)
                (< ty.operand debug.types.len)
                (!= (array-ref debug.types.slots ty.operand).tag 0))]
            [(= ty.tag 0x24)
              (and
                (> ty.size 0)
                (<= ty.size 255)
                (> ty.operand 0)
                (<= ty.operand 255))]
            [(= ty.tag 0x0f)
              (and (> ty.size 0) (<= ty.size 255) (>= ty.operand 0))]
            [else (or (= ty.tag 0x13) (= ty.tag 0x3b))]))
        (return (Err "invalid DWARF type directive")))
      (let
        [owner : i64 debug.types.len]
        (dbg_types.push-ref!
          (&mut debug.types)
          (dbg.DebugType
            ty.tag
            ty.size
            ty.operand
            (string.copy (& ty.name))
            debug.members.len
            0))
        (when
          (> ty.member-count 0)
          (unless
            (and
              (= ty.tag 0x13)
              (>= ty.first-member 0)
              (<= (+ ty.first-member ty.member-count) unit-in.dwarf-members.len))
            (return (Err "invalid DWARF member directive")))
          (for [m
            (iterator.range ty.first-member (+ ty.first-member ty.member-count))]
            (let
              [mem : (& u dbg.DebugMember)
                (& (array-ref unit-in.dwarf-members.slots m))]
              (unless
                (and
                  (>= mem.type 0)
                  (>= mem.offset 0)
                  (<= mem.offset (array-ref debug.types.slots owner).size))
                (return (Err "invalid DWARF member directive")))
              (set!
                (array-ref debug.types.slots owner).member-count
                (+ (array-ref debug.types.slots owner).member-count 1))
              (dbg_members.push-ref!
                (&mut debug.members)
                (dbg.DebugMember mem.type mem.offset (string.copy (& mem.name))))))))))
  (Ok unit))

(define (apply-pre-parse-windows!
  [image : (&mut asm.Image)]
  [codeview : (&mut cv.Debug)]
  [unit-in : (& MirDebugUnit)]) : asm.Status
  (let
    [saved-section : i64 image.current]
    (when
      unit-in.cv-stringtable
      (try (asm.select-coff-section! image ".debug$S" 1 0 0 -1))
      (try (asm.emit-data-le! image 4 4))
      (let
        [section : i64 image.current]
        (unless
          (< codeview.section 0)
          (return (Err "invalid CodeView string table")))
        (set! codeview.section section)
        (when
          (< (array-ref image.items.slots section).alignment 4)
          (set! (array-ref image.items.slots section).alignment 4))))
    (for [i (iterator.range 0 unit-in.files.len)]
      (paths.push-ref!
        (&mut codeview.files)
        (string.copy (& (array-ref unit-in.files.slots i)))))
    (for [i (iterator.range 0 unit-in.cv-function-ids.len)]
      (let
        [id : i64 (array-ref unit-in.cv-function-ids.slots i)]
        (unless
          (= id codeview.functions.len)
          (return (Err "invalid CodeView function ID")))
        (cv_functions.push-ref!
          (&mut codeview.functions)
          (cv.Function (cv_lines.new) -1 -1 false))))
    (set! image.current saved-section)
    (Ok unit)))

(define (apply-post-parse-windows!
  [codeview : (&mut cv.Debug)]
  [unit-in : (& MirDebugUnit)]) : asm.Status
  (when
    unit-in.cv-checksums
    (unless
      (and (>= codeview.section 0) (not codeview.checksums))
      (return (Err "invalid CodeView checksums table")))
    (set! codeview.checksums true))
  (Ok unit))

;; Per-function emission. A MIR function's rows are keyed by instruction index;
;; the emitter calls `before` and `after` around every instruction and `end`
;; once past the last. `kind` classifies the instruction for the call frame.
(define mir-debug-kind-other : i64
  0)
(define mir-debug-kind-push : i64
  1)

;; `mov %rsp, %rbp`
(define mir-debug-kind-frame : i64
  2)

;; `pop %rbp`
(define mir-debug-kind-leave : i64
  3)

;; `ret` or a tail `jmp`
(define mir-debug-kind-exit : i64
  4)

;; `epilogue`: 0 in the body, 1 after `pop %rbp`, 2 after the exit that ends
;; the epilogue (the next instruction, if any, starts a framed block again).
(defstruct MirDebugEmit
  (fn i64)
  (loc i64)
  (loc-end i64)
  (prologue? bool)
  (pushes i64)
  (epilogue i64))

(define (mir-debug-emit-none) : MirDebugEmit
  (MirDebugEmit -1 0 0 false 0 0))

;; x86 encoding -> DWARF x86-64 register number.
(define (dwarf-register [r : i64]) : i64
  (cond
    [(= r 1) 2]
    [(= r 2) 1]
    [(= r 4) 7]
    [(= r 5) 6]
    [(= r 6) 4]
    [(= r 7) 5]
    [else r]))

(define (frame-established! [debug : (&mut dbg.Debug)] [image : (& asm.Image)]) : unit
  (dbg.record-action! debug image (dbg.Action.CfaRegister 6))
  (dbg.record-action! debug image (dbg.Action.CfaOffset 16)))

(define (mir-debug-emit-begin!
  [debug : (&mut dbg.Debug)]
  [image : (& asm.Image)]
  [unit-in : (& u MirDebugUnit)]
  [index : i64]) : MirDebugEmit
  (when
    (or (< index 0) (>= index unit-in.fns.len))
    (return (mir-debug-emit-none)))
  (let
    [f : (& u MirDebugFn) (& (array-ref unit-in.fns.slots index))]
    [frame? : bool (and f.frame? (not image.coff))]
    (when
      frame?
      (set! debug.frames true)
      (dbg.record-action! debug image (dbg.Action.Start)))
    (MirDebugEmit
      index
      (* f.loc-start 2)
      (* (+ f.loc-start f.loc-count) 2)
      frame?
      0
      0)))

(define (location!
  [debug : (&mut dbg.Debug)]
  [codeview : (&mut cv cv.Debug)]
  [image : (& asm.Image)]
  [function-id : i64]
  [packed : i64]) : unit
  (let
    [file : i64 (shr packed 40)]
    [line : i64 (bit-and (shr packed 16) 0xffffff)]
    [col : i64 (bit-and packed 0xffff)]
    (cond
      [image.coff
        (when
          (and (>= function-id 0) (< function-id codeview.functions.len))
          (let
            [f : (&mut cv cv.Function)
              (&mut (array-ref codeview.functions.slots function-id))]
            (when (> col 0) (set! f.columns true))
            (cv_lines.push-ref!
              (&mut f.rows)
              (cv.Line (asm.current-position image) file line col))))]
      [else
        (set! debug.lines true)
        (dbg.record-action! debug image (dbg.Action.Line file line col))])))

(define (rows-through!
  [st : (&mut MirDebugEmit)]
  [debug : (&mut dbg.Debug)]
  [codeview : (&mut cv.Debug)]
  [image : (& asm.Image)]
  [unit-in : (& u MirDebugUnit)]
  [rel : i64]) : unit
  (let
    [function-id : i64 (array-ref unit-in.fns.slots st.fn).function-id]
    (while (and
      (< st.loc st.loc-end)
      (<= (array-ref unit-in.locs.slots st.loc) rel))
      (location!
        debug
        codeview
        image
        function-id
        (array-ref unit-in.locs.slots (+ st.loc 1)))
      (+= st.loc 2))))

(define (mir-debug-emit-before!
  [st : (&mut MirDebugEmit)]
  [debug : (&mut dbg.Debug)]
  [codeview : (&mut cv.Debug)]
  [image : (& asm.Image)]
  [unit-in : (& u MirDebugUnit)]
  [rel : i64]) : unit
  (when (< st.fn 0) (return unit))
  (when (= st.epilogue 2) (frame-established! debug image) (set! st.epilogue 0))
  (rows-through! st debug codeview image unit-in rel))

;; The call frame of the framed prologue `push %rbp; mov %rsp, %rbp; push
;; <callee-saved>...` and of each `pop %rbp; ret|jmp` epilogue.
(define (mir-debug-emit-after!
  [st : (&mut MirDebugEmit)]
  [debug : (&mut dbg.Debug)]
  [image : (& asm.Image)]
  [kind : i64]
  [reg : i64]) : unit
  (unless (>= st.fn 0) (return unit))
  (cond
    [st.prologue?
      (cond
        [(and (= kind mir-debug-kind-push) (= st.pushes 0))
          (dbg.record-action! debug image (dbg.Action.CfaOffset 16))
          (dbg.record-action! debug image (dbg.Action.RegisterOffset 6 2))
          (set! st.pushes 1)]
        [(= kind mir-debug-kind-frame)
          (dbg.record-action! debug image (dbg.Action.CfaRegister 6))]
        [(= kind mir-debug-kind-push)
          (dbg.record-action!
            debug
            image
            (dbg.Action.RegisterOffset (dwarf-register reg) (+ st.pushes 2)))
          (+= st.pushes 1)]
        [else (set! st.prologue? false)])]
    [(< st.pushes 1) unit]
    [(= kind mir-debug-kind-leave)
      (dbg.record-action! debug image (dbg.Action.CfaRegister 7))
      (dbg.record-action! debug image (dbg.Action.CfaOffset 8))
      (set! st.epilogue 1)]
    [(and (= st.epilogue 1) (= kind mir-debug-kind-exit)) (set! st.epilogue 2)]
    [else unit]))

;; Close the function at `end-id`, defined at its end: the remaining rows, the
;; frame and the CodeView line table of `fn-id`.
(define (mir-debug-emit-end!
  [st : (&mut MirDebugEmit)]
  [debug : (&mut dbg.Debug)]
  [codeview : (&mut cv cv.Debug)]
  [image : (& asm.Image)]
  [unit-in : (& u MirDebugUnit)]
  [rel-end : i64]
  [fn-id : i64]
  [end-id : i64]) : asm.Status
  (when (< st.fn 0) (return (Ok unit)))
  (rows-through! st debug codeview image unit-in rel-end)
  (let
    [f : (& u MirDebugFn) (& (array-ref unit-in.fns.slots st.fn))]
    (if image.coff
      (when
        (and (>= f.function-id 0) (< f.function-id codeview.functions.len))
        (let
          [cf : (&mut cv cv.Function)
            (&mut (array-ref codeview.functions.slots f.function-id))]
          (unless
            (< cf.begin-id 0)
            (return (Err "invalid CodeView line table")))
          (set! cf.begin-id fn-id)
          (set! cf.end-id end-id))
        (ids.push-ref! (&mut codeview.tables) f.function-id))
      (when f.frame? (dbg.record-action! debug image (dbg.Action.End)))))
  (Ok unit))

(define (emit-text! [image : (&mut asm.Image)] [text : (& str)]) : asm.Status
  (for [i (iterator.range 0 (string.string-length text))]
    (try (asm.emit-data-le! image (cast (string.string-ref text i) : i64) 1)))
  (Ok unit))

(define (emit-word! [image : (&mut asm.Image)] [id : i64] [value : i64]) : asm.Status
  (asm.emit-data-expr! image (sym.Expression id -1 value "") 8))

;; The function's fatal-backtrace map row (`compiler-backend-backtrace-
;; function-entry`): its text range, display name, path, line and column.
(define (mir-debug-emit-backtrace-row!
  [image : (&mut asm.Image)]
  [st : (& MirDebugEmit)]
  [unit-in : (& u MirDebugUnit)]
  [fn-id : i64]
  [end-id : i64]
  [link : (& str)]
  [function-section : bool]) : asm.Status
  (when
    (or (< st.fn 0) (< (array-ref unit-in.fns.slots st.fn).function-id 0))
    (return (Ok unit)))
  (let
    [f : (& u MirDebugFn) (& (array-ref unit-in.fns.slots st.fn))]
    [name-id : i64 (sym.temporary! (&mut image.table))]
    [path-id : i64 (sym.temporary! (&mut image.table))]
    (try
      (if image.coff
        (asm.select-section! image ".rdata$TLBSM" 1 0 0 -1 "")
        (asm.select-section! image "tl_backtrace_string_data" 1 2 0 -1 "")))
    (try (asm.define-label-id! image name-id))
    (try (emit-text! image (& f.bt-name)))
    (try (asm.define-label-id! image path-id))
    (try (emit-text! image (& f.bt-path)))
    (try
      (cond
        [(and image.coff function-section)
          (asm.select-section! image ".rdata$TLBTM" 1 0 5 fn-id "")]
        [image.coff (asm.select-section! image ".rdata$TLBTM" 1 0 0 -1 "")]
        [function-section
          (asm.select-section! image "tl_backtrace_map_data" 1 130 0 -1 link)]
        [else
          (asm.select-section! image "tl_backtrace_map_data" 1 130 0 -1 ".text")]))
    (try (asm.emit-align! image 8))
    (try (emit-word! image fn-id 0))
    (try (emit-word! image end-id 0))
    (try (emit-word! image name-id 0))
    (try (emit-word! image -1 (string.string-length (& f.bt-name))))
    (try (emit-word! image path-id 0))
    (try (emit-word! image -1 (string.string-length (& f.bt-path))))
    (try (emit-word! image -1 f.line))
    (emit-word! image -1 f.column)))