;; compiler_x64_mir_debug.tl - Direct module-level DWARF and CodeView metadata
;; for MirObjectUnit without module-level text directives.
(import compiler_coff_asm_codeview as cv)
(import compiler_linux_asm_debug as dbg)
(import compiler_linux_asm_layout as asm)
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

(defstruct MirDebugUnit
  (files paths.Vec)
  (dwarf-primary-file i64)
  (dwarf-types dbg_types.Vec)
  (dwarf-members dbg_members.Vec)
  (cv-stringtable bool)
  (cv-checksums bool)
  (cv-function-ids ids.Vec))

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