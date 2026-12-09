;; DWARF and call-frame programs use final fragment offsets. Every address
;; entering a non-allocating debug section retains a relocation to its code.
(import compiler_linux_asm_layout as asm)
(import compiler_linux_asm_directives as dir)
(import compiler_linux_asm_symbols as sym)
(import compiler_linux_asm_resolve as resolve)
(import compiler_x64_encode as x64)
(import compiler_x64_encode_operands as op)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le)
(import stdlib.leb128)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.fs)
(import stdlib.vector)

(defenum Action
  (Line i64 i64 i64)
  (Function i64 String)
  (Parameter i64 i64 i64 i64 String)
  (Home)
  (Leave)
  (Resume)
  (Start)
  (End)
  (CfaOffset i64)
  (CfaRegister i64)
  (RegisterOffset i64 i64))

(defstruct Event
  (at sym.Position)
  (action Action))

(import (vector.vector Event core) as events)
(import (vector.vector events.Vec core) as lists)
(import (vector.vector String core) as files)

(defstruct DebugType
  (tag i64)
  (size i64)
  (operand i64)
  (name String)
  (first-member i64)
  (member-count i64))

(defstruct DebugMember
  (type i64)
  (offset i64)
  (name String))

(import (vector.vector DebugType core) as debug_types)
(import (vector.vector DebugMember core) as debug_members)

(defstruct Debug
  (types debug_types.Vec)
  (members debug_members.Vec)
  (paths files.Vec)
  (by-section lists.Vec)
  (lines bool)
  (frames bool)
  (primary-file i64)
  (in-function bool)
  (after-leave bool))

(define (new) : Debug
  (Debug
    (debug_types.Vec (__tl_make-array DebugType 0) 0)
    (debug_members.Vec (__tl_make-array DebugMember 0) 0)
    (files.new)
    (lists.new)
    false
    false
    0
    false
    false))

(define (reg [name : (& str)]) : dir.Number
  (match (string.copy name)
    ["%rax" (Ok 0)]
    ["%rdx" (Ok 1)]
    ["%rcx" (Ok 2)]
    ["%rbx" (Ok 3)]
    ["%rsi" (Ok 4)]
    ["%rdi" (Ok 5)]
    ["%rbp" (Ok 6)]
    ["%rsp" (Ok 7)]
    ["%r8" (Ok 8)]
    ["%r9" (Ok 9)]
    ["%r10" (Ok 10)]
    ["%r11" (Ok 11)]
    ["%r12" (Ok 12)]
    ["%r13" (Ok 13)]
    ["%r14" (Ok 14)]
    ["%r15" (Ok 15)]
    ["%rip" (Ok 16)]
    [_ (Err "unknown .cfi register")]))

(define (record-action!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [action : Action]) : unit
  (let
    [id image.current]
    [pos (asm.position (& (array-ref image.items.slots id)) id)]
    (while (<= debug.by-section.len id)
      (lists.push-ref! (&mut debug.by-section) (events.new)))
    (events.push-ref!
      (&mut (array-ref debug.by-section.slots id))
      (Event pos action))))

;; In framed scalar text a leave is followed by the terminating ret or jmp.
;; The byte immediately after the terminator can be a different CFG block.
(define (instruction-boundary!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [leave? : bool]) : unit
  (cond
    [debug.after-leave
      (record-action! debug image (Resume))
      (set! debug.after-leave false)]
    [leave?
      (record-action! debug image (Leave))
      (set! debug.after-leave true)]
    [else unit]))

(define (record-dwarf!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [word : (& str)]
  [args : (& str)]) : asm.Status
  (cond
    [(string.eq word ".tl_dwarf_unit")
      (let
        [file (try (dir.number args))]
        (unless
          (and (= debug.primary-file 0) (> file 0) (<= file debug.paths.len))
          (return (Err "invalid DWARF primary file")))
        (set! debug.primary-file file))]
    [(string.eq word ".tl_dwarf_home")
      (unless debug.in-function (return (Err "DWARF home outside function")))
      (record-action! debug image (Home))]
    [else
      (let
        [i : i64 0]
        [first (try (dir.number (& (dir.argument args (&mut i)))))]
        [parameter? (string.eq word ".tl_dwarf_parameter")]
        [type? (string.eq word ".tl_dwarf_type")]
        [member? (string.eq word ".tl_dwarf_member")]
        [second
          (if (or parameter? type? member?)
            (try (dir.number (& (dir.argument args (&mut i)))))
            0)]
        [third
          (if (or parameter? type?)
            (try (dir.number (& (dir.argument args (&mut i)))))
            0)]
        [indirect
          (if parameter?
            (try (dir.number (& (dir.argument args (&mut i)))))
            0)]
        [text (buf.byte-buf-builder-new)]
        (try
          (dir.literal!
            (&mut text)
            (& (op.range args i (string.string-length args)))))
        (let
          [name (buf.byte-buf-builder-finish-string (& text))]
          (cond
            [(string.eq word ".tl_dwarf_function")
              (unless
                (and
                  (> debug.primary-file 0)
                  (not debug.in-function)
                  (> first 0)
                  (<= first debug.paths.len))
                (return (Err "invalid DWARF function directive")))
              (set! debug.in-function true)
              (record-action! debug image (Function first name))]
            [parameter?
              (unless
                (and
                  debug.in-function
                  (>= first -2)
                  (< first debug.types.len)
                  (or (= indirect 0) (and (= indirect 1) (= third 0))))
                (return (Err "invalid DWARF parameter directive")))
              (record-action!
                debug
                image
                (Parameter first second third indirect name))]
            [type?
              (unless
                (and
                  (> debug.primary-file 0)
                  (not debug.in-function)
                  (>= second 0)
                  (cond
                    [(= first 0)
                      (and
                        (>= third 0)
                        (< third debug.types.len)
                        (not (= (array-ref debug.types.slots third).tag 0)))]
                    [(= first 0x24)
                      (and
                        (> second 0)
                        (<= second 255)
                        (> third 0)
                        (<= third 255))]
                    [(= first 0x0f)
                      (and (> second 0) (<= second 255) (>= third 0))]
                    [else (or (= first 0x13) (= first 0x3b))]))
                (return (Err "invalid DWARF type directive")))
              (debug_types.push-ref!
                (&mut debug.types)
                (DebugType first second third name debug.members.len 0))]
            [member?
              (let
                [owner (- debug.types.len 1)]
                (unless
                  (and
                    (not debug.in-function)
                    (>= owner 0)
                    (= (array-ref debug.types.slots owner).tag 0x13)
                    (>= first 0)
                    (>= second 0)
                    (<= second (array-ref debug.types.slots owner).size))
                  (return (Err "invalid DWARF member directive")))
                (set!
                  (array-ref debug.types.slots owner).member-count
                  (+ (array-ref debug.types.slots owner).member-count 1))
                (debug_members.push-ref!
                  (&mut debug.members)
                  (DebugMember first second name)))]
            [else (return (Err "unknown TypeLisp DWARF directive"))])))])
  (Ok unit))

(define (record!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [word : (& str)]
  [args : (& src str)]) : asm.Status
  (let
    [n (string.string-length args)]
    [head (x64.word-end args)]
    [first : String (op.range args 0 head)]
    [rest : String (op.range args head n)]
    (cond
      [(string.is-string-prefix-at word ".tl_dwarf_" 0)
        (record-dwarf! debug image word args)]
      [(string.eq word ".file")
        (let
          [num (try (dir.number (& first)))]
          [path (buf.byte-buf-builder-new)]
          (try (dir.literal! (&mut path) (& rest)))
          (let
            [name (buf.byte-buf-builder-finish-string (& path))]
            (push-file! debug num (& name))))]
      [(string.eq word ".loc")
        (let
          [file (try (dir.number (& first)))]
          [k (x64.word-end (& rest))]
          [line (try (dir.number (& (op.range (& rest) 0 k))))]
          [column-text : String
            (op.range (& rest) k (string.string-length (& rest)))]
          [col : i64
            (if (= 0 (string.string-length (& column-text)))
              0
              (try (dir.number (& column-text))))]
          (push-loc! debug image file line col))]
      [(string.eq word ".cfi_startproc")
        (push-cfi-startproc! debug image)
        (Ok unit)]
      [(string.eq word ".cfi_endproc")
        (push-cfi-endproc! debug image)
        (Ok unit)]
      [(string.eq word ".cfi_def_cfa_offset")
        (push-cfi-def-cfa-offset! debug image (try (dir.number args)))
        (Ok unit)]
      [(string.eq word ".cfi_def_cfa_register")
        (push-cfi-def-cfa-register! debug image (try (reg args)))]
      [(string.eq word ".cfi_offset")
        (let
          [i : i64 0]
          [r (try (reg (& (dir.argument args (&mut i)))))]
          [offset (try (dir.number (& (dir.argument args (&mut i)))))]
          (push-cfi-offset! debug image r offset))]
      [else (Err "unsupported .cfi directive")])))

(define (dwarf-reg-from-x64 [hw-reg : i64]) : i64
  (match hw-reg
    [0 0]
    [1 2]
    [2 1]
    [3 3]
    [4 7]
    [5 6]
    [6 4]
    [7 5]
    [_
      (if (and (>= hw-reg 8) (<= hw-reg 15))
        hw-reg
        -1)]))

(define (push-file! [debug : (&mut Debug)] [num : i64] [path : (& str)]) : asm.Status
  (unless
    (and (> num 0) (<= num (+ debug.paths.len 1)))
    (return (Err "invalid .file number")))
  (if (> num debug.paths.len)
    (files.push-ref! (&mut debug.paths) (string.copy path))
    (unless
      (string.eq (& (array-ref debug.paths.slots (- num 1))) path)
      (return (Err ".file number redefined"))))
  (Ok unit))

(define (push-loc!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [file : i64]
  [line : i64]
  [col : i64]) : asm.Status
  (unless
    (and (> file 0) (<= file debug.paths.len) (>= line 0) (>= col 0))
    (return (Err "invalid .loc")))
  (set! debug.lines true)
  (record-action! debug image (Line file line col))
  (Ok unit))

(define (push-cfi-startproc! [debug : (&mut Debug)] [image : (& asm.Image)]) : unit
  (set! debug.frames true)
  (record-action! debug image (Start)))

(define (push-cfi-endproc! [debug : (&mut Debug)] [image : (& asm.Image)]) : unit
  (set! debug.frames true)
  (set! debug.in-function false)
  (set! debug.after-leave false)
  (record-action! debug image (End)))

(define (push-cfi-def-cfa-offset!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [offset : i64]) : unit
  (set! debug.frames true)
  (record-action! debug image (CfaOffset offset)))

(define (push-cfi-def-cfa-register!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [dwarf-reg : i64]) : asm.Status
  (unless
    (and (>= dwarf-reg 0) (<= dwarf-reg 16))
    (return (Err "unknown .cfi register")))
  (set! debug.frames true)
  (record-action! debug image (CfaRegister dwarf-reg))
  (Ok unit))

(define (push-cfi-offset!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [dwarf-reg : i64]
  [offset : i64]) : asm.Status
  (unless
    (and (>= dwarf-reg 0) (<= dwarf-reg 16))
    (return (Err "unknown .cfi register")))
  (unless
    (and (<= offset 0) (= 0 (% offset 8)))
    (return (Err "invalid .cfi_offset")))
  (set! debug.frames true)
  (record-action! debug image (RegisterOffset dwarf-reg (/ offset -8)))
  (Ok unit))

(define (push-dwarf-unit! [debug : (&mut Debug)] [file : i64]) : asm.Status
  (unless
    (and (= debug.primary-file 0) (> file 0) (<= file debug.paths.len))
    (return (Err "invalid DWARF primary file")))
  (set! debug.primary-file file)
  (Ok unit))

(define (push-dwarf-type!
  [debug : (&mut Debug)]
  [tag : i64]
  [size : i64]
  [operand : i64]
  [name : (& str)]) : asm.Status
  (unless
    (and
      (> debug.primary-file 0)
      (not debug.in-function)
      (>= size 0)
      (cond
        [(= tag 0)
          (and
            (>= operand 0)
            (< operand debug.types.len)
            (!= (array-ref debug.types.slots operand).tag 0))]
        [(= tag 0x24)
          (and (> size 0) (<= size 255) (> operand 0) (<= operand 255))]
        [(= tag 0x0f) (and (> size 0) (<= size 255) (>= operand 0))]
        [else (or (= tag 0x13) (= tag 0x3b))]))
    (return (Err "invalid DWARF type directive")))
  (debug_types.push-ref!
    (&mut debug.types)
    (DebugType tag size operand (string.copy name) debug.members.len 0))
  (Ok unit))

(define (push-dwarf-member!
  [debug : (&mut Debug)]
  [type-id : i64]
  [offset : i64]
  [name : (& str)]) : asm.Status
  (let
    [owner (- debug.types.len 1)]
    (unless
      (and
        (not debug.in-function)
        (>= owner 0)
        (= (array-ref debug.types.slots owner).tag 0x13)
        (>= type-id 0)
        (>= offset 0)
        (<= offset (array-ref debug.types.slots owner).size))
      (return (Err "invalid DWARF member directive")))
    (set!
      (array-ref debug.types.slots owner).member-count
      (+ (array-ref debug.types.slots owner).member-count 1))
    (debug_members.push-ref!
      (&mut debug.members)
      (DebugMember type-id offset (string.copy name)))
    (Ok unit)))

(define (push-dwarf-function!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [file : i64]
  [name : (& str)]) : asm.Status
  (unless
    (and
      (> debug.primary-file 0)
      (not debug.in-function)
      (> file 0)
      (<= file debug.paths.len))
    (return (Err "invalid DWARF function directive")))
  (set! debug.in-function true)
  (record-action! debug image (Function file (string.copy name)))
  (Ok unit))

(define (push-dwarf-parameter!
  [debug : (&mut Debug)]
  [image : (& asm.Image)]
  [type-id : i64]
  [slot : i64]
  [extra : i64]
  [indirect : i64]
  [name : (& str)]) : asm.Status
  (unless
    (and
      debug.in-function
      (>= type-id -2)
      (< type-id debug.types.len)
      (or (= indirect 0) (and (= indirect 1) (= extra 0))))
    (return (Err "invalid DWARF parameter directive")))
  (record-action!
    debug
    image
    (Parameter type-id slot extra indirect (string.copy name)))
  (Ok unit))

(define (push-dwarf-home! [debug : (&mut Debug)] [image : (& asm.Image)]) : asm.Status
  (unless debug.in-function (return (Err "DWARF home outside function")))
  (record-action! debug image (Home))
  (Ok unit))

(define (u8! [b : (&mut buf.ByteBufBuilder)] [v : i64]) : unit
  (buf.byte-buf-builder-push b (cast v : u8)))

(define (address!
  [s : (&mut asm.Section)]
  [section : i64]
  [offset : i64]
  [width : i64]
  [ty : i64]) : unit
  (asm.add-rela! s s.raw.len (SectionAddress section) ty offset)
  (asm.emit-le! (&mut s.raw) 0 width))

(define (cstring! [b : (&mut buf.ByteBufBuilder)] [s : (& str)]) : unit
  (buf.byte-buf-builder-append-string b (string.copy s))
  (u8! b 0))

(define (primary-path [debug : (& d Debug)]) : (& d str)
  (& (array-ref debug.paths.slots (- debug.primary-file 1))))

(define (comp-dir [path : (& str)]) : String
  (if (fs.path-absolute? path)
    (fs.dirname path)
    "."))

(define (line-header! [b : (&mut buf.ByteBufBuilder)] [debug : (& Debug)]) : unit
  (let
    [v5? (> debug.primary-file 0)]
    (byte_le.push-u32! b 0)
    (byte_le.push-u16!
      b
      (if v5?
        5
        3))
    (when v5? (u8! b 8) (u8! b 0))
    (let
      [length-at b.len]
      (byte_le.push-u32! b 0)
      (u8! b 1)
      (when v5? (u8! b 1))
      ;; Default is_stmt, line base, line range, opcode base and operand counts.
      (let
        [header : (Array u8 16) (array 1 251 14 13 0 1 1 1 1 0 0 0 1 0 0 1)]
        (for [i (iterator.range 0 16)]
          (buf.byte-buf-builder-push b (array-ref header i))))
      (if v5?
        (begin
          ;; Directories and files both use DW_LNCT_path / DW_FORM_string.
          ;; Entry zero is the CU's source. Existing .file IDs stay one-based.
          (u8! b 1)
          (u8! b 1)
          (u8! b 8)
          (u8! b 1)
          (cstring! b (& (comp-dir (primary-path debug))))
          (u8! b 1)
          (u8! b 1)
          (u8! b 8)
          (leb128.push-unsigned! b debug.paths.len)
          (cstring! b (primary-path debug))
          (for [i (iterator.range 0 debug.paths.len)]
            (unless
              (= (+ i 1) debug.primary-file)
              (cstring! b (& (array-ref debug.paths.slots i))))))
        (begin
          (u8! b 0)
          (for [i (iterator.range 0 debug.paths.len)]
            (cstring! b (& (array-ref debug.paths.slots i)))
            (u8! b 0)
            (u8! b 0)
            (u8! b 0))
          (u8! b 0)))
      (byte_le.set-u32! (&mut b.slots) length-at (- b.len (+ length-at 4))))))

;; File zero is the primary source in DWARF5. Keep the existing .file/.loc
;; IDs at the assembly boundary and project both line rows and DIEs together.
(define (line-file [file : i64] [primary : i64]) : i64
  (cond
    [(= primary 0) file]
    [(= file primary) 0]
    [(> file primary) (- file 1)]
    [else file]))

(define (line-program!
  [s : (&mut asm.Section)]
  [code : (& asm.Section)]
  [id : i64]
  [rows : (& rows events.Vec)]
  [primary : i64]) : bool
  (let
    [pc : i64 0]
    [line : i64 1]
    [file : i64 1]
    [col : i64 0]
    [started false]
    (for [i (iterator.range 0 rows.len)]
      (let
        [row : (& rows Event) (& (array-ref rows.slots i))]
        (match row.action
          [(Home)
            (when
              started
              (let
                [at (asm.label-address code (& row.at))]
                (unless
                  (= at pc)
                  (u8! (&mut s.raw) 2)
                  (leb128.push-unsigned! (&mut s.raw) (- at pc))
                  (set! pc at))
                (u8! (&mut s.raw) 10)
                ;; DW_LNS_set_prologue_end
                (u8! (&mut s.raw) 1)))]
          [(Line source-file ln c)
            (let
              [f (line-file source-file primary)]
              [at (asm.label-address code (& row.at))]
              (unless
                started
                (u8! (&mut s.raw) 0)
                (u8! (&mut s.raw) 9)
                (u8! (&mut s.raw) 2)
                (address! s id at 8 1)
                (set! started true)
                (set! pc at))
              (unless
                (= f file)
                (u8! (&mut s.raw) 4)
                (leb128.push-unsigned! (&mut s.raw) f)
                (set! file f))
              (unless
                (= c col)
                (u8! (&mut s.raw) 5)
                (leb128.push-unsigned! (&mut s.raw) c)
                (set! col c))
              (unless
                (= ln line)
                (u8! (&mut s.raw) 3)
                (leb128.push-signed! (&mut s.raw) (- ln line))
                (set! line ln))
              (unless
                (= at pc)
                (u8! (&mut s.raw) 2)
                (leb128.push-unsigned! (&mut s.raw) (- at pc))
                (set! pc at))
              (u8! (&mut s.raw) 1))]
          [_ unit])))
    (when
      started
      (u8! (&mut s.raw) 2)
      (leb128.push-unsigned! (&mut s.raw) (- code.size pc))
      (u8! (&mut s.raw) 0)
      (u8! (&mut s.raw) 1)
      (u8! (&mut s.raw) 1))
    started))

(define (cie! [s : (&mut asm.Section)]) : unit
  (let
    [b : (Array u8 24)
      (array 20 0 0 0 0 0 0 0 1 122 82 0 1 120 16 1 27 12 7 8 144 1 0 0)]
    (for [i (iterator.range 0 24)]
      (buf.byte-buf-builder-push (&mut s.raw) (array-ref b i))))
  (set! s.alignment 8))

(define (advance! [b : (&mut buf.ByteBufBuilder)] [n : i64]) : unit
  (cond
    [(= n 0) unit]
    [(< n 64) (u8! b (+ 64 n))]
    [(< n 256)
      (u8! b 2)
      (u8! b n)]
    [(< n 65536)
      (u8! b 3)
      (byte_le.push-u16! b n)]
    [else
      (u8! b 4)
      (byte_le.push-u32! b n)]))

(define (frame-program!
  [s : (&mut asm.Section)]
  [code : (& asm.Section)]
  [id : i64]
  [rows : (& rows events.Vec)]) : asm.Status
  (let
    [fde : i64 -1]
    [start : i64 0]
    [pc : i64 0]
    (for [i (iterator.range 0 rows.len)]
      (let
        [row : (& rows Event) (& (array-ref rows.slots i))]
        [at (asm.label-address code (& row.at))]
        (match row.action
          [(or (Line _ _ _) (Function _ _) (Parameter _ _ _ _ _) (Home) (Leave)
               (Resume))
            unit]
          [(Start)
            (when (>= fde 0) (return (Err "nested .cfi_startproc")))
            (set! fde s.raw.len)
            (set! start at)
            (set! pc at)
            (byte_le.push-u32! (&mut s.raw) 0)
            (byte_le.push-u32! (&mut s.raw) (+ fde 4))
            (address! s id at 4 2)
            (byte_le.push-u32! (&mut s.raw) 0)
            (u8! (&mut s.raw) 0)]
          [(End)
            (when (< fde 0) (return (Err ".cfi_endproc without start")))
            (while (!= 0 (% s.raw.len 4))
              (u8! (&mut s.raw) 0))
            (byte_le.set-u32! (&mut s.raw.slots) fde (- s.raw.len (+ fde 4)))
            (byte_le.set-u32! (&mut s.raw.slots) (+ fde 12) (- at start))
            (set! fde -1)]
          [_
            (when (< fde 0) (return (Err ".cfi directive outside a procedure")))
            (advance! (&mut s.raw) (- at pc))
            (set! pc at)
            (match row.action
              [(CfaOffset v)
                (u8! (&mut s.raw) 14)
                (leb128.push-unsigned! (&mut s.raw) v)]
              [(CfaRegister r)
                (u8! (&mut s.raw) 13)
                (leb128.push-unsigned! (&mut s.raw) r)]
              [(RegisterOffset r offset)
                (u8! (&mut s.raw) (+ 128 r))
                (leb128.push-unsigned! (&mut s.raw) offset)]
              [_ unit])])))
    (if (< fde 0)
      (Ok unit)
      (Err "unclosed .cfi_startproc"))))

(define (abbreviations! [s : (&mut asm.Section)]) : unit
  ;; A DWARF 4 compilation unit with section ranges, followed by subprogram
  ;; DIEs. high_pc is an unsigned size relative to low_pc.
  (let
    [bytes : (Array u8 29)
      (array
        1
        17
        1
        16
        23
        85
        23
        3
        8
        37
        8
        19
        5
        0
        0
        2
        46
        0
        3
        8
        63
        12
        17
        1
        18
        7
        0
        0
        0)]
    (for [i (iterator.range 0 29)]
      (buf.byte-buf-builder-push (&mut s.raw) (array-ref bytes i)))))

;; DWARF5 abbreviations. The numeric pairs are DW_AT / DW_FORM.
(define (abbrev!
  [s : (&mut asm.Section)]
  [code : i64]
  [tag : i64]
  [children : i64]
  [attributes : (& (Slice u8))]) : unit
  (u8! (&mut s.raw) code)
  (u8! (&mut s.raw) tag)
  (u8! (&mut s.raw) children)
  (for [i (iterator.range 0 (length attributes))]
    (buf.byte-buf-builder-push (&mut s.raw) (array-ref attributes i)))
  (u8! (&mut s.raw) 0)
  (u8! (&mut s.raw) 0))

(define (v5-abbreviations! [s : (&mut asm.Section)]) : unit
  ;; compile_unit: producer/string, language/data2, name/string,
  ;; comp_dir/string, stmt_list/sec_offset, ranges/sec_offset.
  (abbrev!
    s
    1
    0x11
    1
    (&
      (ann
        (array 0x25 0x8 0x13 0x5 0x3 0x8 0x1b 0x8 0x10 0x17 0x55 0x17)
        : (Array u8 12))))
  ;; subprogram: name/string, decl_file/udata, low_pc/addr,
  ;; high_pc/data8, frame_base/exprloc. Provenance has a body span.
  (let
    [attrs : (Array u8 10) (array 0x3 0x8 0x3a 0xf 0x11 0x1 0x12 0x7 0x40 0x18)]
    (abbrev! s 2 0x2e 1 (& attrs))
    (abbrev! s 7 0x2e 0 (& attrs)))
  ;; formal_parameter: name/string, type/ref4, location/sec_offset.
  (abbrev!
    s
    3
    0x05
    0
    (& (ann (array 0x3 0x8 0x49 0x13 0x2 0x17) : (Array u8 6))))
  ;; An unavailable or unsupported parameter has no type/location in this
  ;; slice. Hidden physical parameters additionally carry artificial=true.
  (abbrev! s 4 0x05 0 (& (ann (array 0x3 0x8) : (Array u8 2))))
  (abbrev! s 5 0x05 0 (& (ann (array 0x3 0x8 0x34 0x19) : (Array u8 4))))
  ;; base_type: name/string, byte_size/data1, encoding/data1.
  (abbrev! s 6 0x24 0 (& (ann (array 0x3 0x8 0xb 0xb 0x3e 0xb) : (Array u8 6))))
  ;; structure_type: name/string, byte_size/udata.
  (abbrev! s 8 0x13 1 (& (ann (array 0x3 0x8 0xb 0xf) : (Array u8 4))))
  ;; member: name/string, type/ref4, data_member_location/udata.
  (abbrev!
    s
    9
    0x0d
    0
    (& (ann (array 0x3 0x8 0x49 0x13 0x38 0xf) : (Array u8 6))))
  ;; pointer_type: byte_size/data1, type/ref4.
  (abbrev! s 10 0x0f 0 (& (ann (array 0xb 0xb 0x49 0x13) : (Array u8 4))))
  (abbrev! s 11 0x3b 0 (& (ann (array 0x3 0x8) : (Array u8 2))))
  (u8! (&mut s.raw) 0))

(define (v5-list-header! [s : (&mut asm.Section)]) : unit
  (byte_le.push-u32! (&mut s.raw) 0)
  (byte_le.push-u16! (&mut s.raw) 5)
  (u8! (&mut s.raw) 8)
  (u8! (&mut s.raw) 0)
  (byte_le.push-u32! (&mut s.raw) 0))

(define (v5-finish! [s : (&mut asm.Section)]) : unit
  (byte_le.set-u32! (&mut s.raw.slots) 0 (- s.raw.len 4)))

(defstruct TypeReference
  (at i64)
  (target i64))

(import (vector.vector TypeReference core) as type_references)

(define (v5-type-reference!
  [b : (&mut buf.ByteBufBuilder)]
  [references : (&mut type_references.Vec)]
  [target : i64]) : unit
  (type_references.push-ref! references (TypeReference b.len target))
  (byte_le.push-u32! b 0))

(define (v5-types!
  [b : (&mut buf.ByteBufBuilder)]
  [debug : (& d Debug)]
  [offsets : (&mut (__tl_dyn-array i64))]) : asm.Status
  (let
    [references (type_references.new)]
    (for [i (iterator.range 0 debug.types.len)]
      (let
        [node : (& d DebugType) (& (array-ref debug.types.slots i))]
        (set!
          (array-ref offsets i)
          (if (= node.tag 0)
            (array-ref offsets node.operand)
            b.len))
        (cond
          [(= node.tag 0) unit]
          [(= node.tag 0x24)
            (u8! b 6)
            (cstring! b (& node.name))
            (u8! b node.size)
            (u8! b node.operand)]
          [(= node.tag 0x13)
            (u8! b 8)
            (cstring! b (& node.name))
            (leb128.push-unsigned! b node.size)
            (for [m
              (iterator.range
                node.first-member
                (+ node.first-member node.member-count))]
              (let
                [member : (& d DebugMember)
                  (& (array-ref debug.members.slots m))]
                (u8! b 9)
                (cstring! b (& member.name))
                (v5-type-reference! b (&mut references) member.type)
                (leb128.push-unsigned! b member.offset)))
            (u8! b 0)]
          [(= node.tag 0x0f)
            (u8! b 10)
            (u8! b node.size)
            (v5-type-reference! b (&mut references) node.operand)]
          [else
            (u8! b 11)
            (cstring! b (& node.name))])))
    (for [i (iterator.range 0 references.len)]
      (let
        [ref (array-ref references.slots i)]
        (unless
          (and (>= ref.target 0) (< ref.target debug.types.len))
          (return (Err "DWARF type reference out of bounds")))
        (byte_le.set-u32! (&mut b.slots) ref.at (array-ref offsets ref.target)))))
  (Ok unit))

(defstruct HomeRange
  (start i64)
  (length i64))

(import (vector.vector HomeRange core) as home_ranges)

(define (v5-close-home!
  [ranges : (&mut home_ranges.Vec)]
  [start : i64]
  [end : i64]) : unit
  (when
    (and (>= start 0) (< start end))
    (home_ranges.push-ref! ranges (HomeRange start (- end start)))))

(define (v5-fbreg! [b : (&mut buf.ByteBufBuilder)] [offset : i64]) : unit
  (u8! b 0x91)
  (leb128.push-signed! b offset))

(define (v5-locations!
  [s : (&mut asm.Section)]
  [id : i64]
  [offset : i64]
  [second : i64]
  [indirect : i64]
  [cfa : i64]
  [ranges : (& home_ranges.Vec)]) : unit
  (let
    [expr (buf.byte-buf-builder-new)]
    (v5-fbreg! (&mut expr) (- offset cfa))
    (cond
      [(= indirect 1) (u8! (&mut expr) 0x06)]
      ;; DW_OP_deref
      [(and (not (= second 0)) (not (= second (+ offset 8))))
        (u8! (&mut expr) 0x93)
        ;; DW_OP_piece
        (u8! (&mut expr) 8)
        (v5-fbreg! (&mut expr) (- second cfa))
        (u8! (&mut expr) 0x93)
        (u8! (&mut expr) 8)]
      [else unit])
    (for [i (iterator.range 0 ranges.len)]
      (let
        [r (array-ref ranges.slots i)]
        (u8! (&mut s.raw) 8)
        ;; DW_LLE_start_length
        (address! s id r.start 8 1)
        (leb128.push-unsigned! (&mut s.raw) r.length)
        (leb128.push-unsigned! (&mut s.raw) expr.len)
        (for [j (iterator.range 0 expr.len)]
          (buf.byte-buf-builder-push (&mut s.raw) (array-ref expr.slots j))))))
  (u8! (&mut s.raw) 0))

(define (v5-function!
  [info : (&mut asm.Section)]
  [locs : (&mut asm.Section)]
  [loc-id : i64]
  [types : (& (__tl_dyn-array i64))]
  [code : (& asm.Section)]
  [id : i64]
  [rows : (& rows events.Vec)]
  [first : i64]
  [last : i64]
  [ranges : (& home_ranges.Vec)]
  [cfa : i64]
  [primary : i64]
  [has-params? : bool]) : unit
  (let
    [fn : (& rows Event) (& (array-ref rows.slots first))]
    [start (asm.label-address code (& fn.at))]
    [end (asm.label-address code (& (array-ref rows.slots last).at))]
    (when (>= start end) (return unit))
    (match (& fn.action)
      [(Function file name)
        (u8!
          (&mut info.raw)
          (if has-params?
            2
            7))
        (cstring! (&mut info.raw) name)
        (leb128.push-unsigned! (&mut info.raw) (line-file file primary))
        (address! info id start 8 1)
        (byte_le.push-u64! (&mut info.raw) (- end start))
        (u8! (&mut info.raw) 1)
        (u8! (&mut info.raw) 0x9c)
        ;; DW_OP_call_frame_cfa
        (for [i (iterator.range (+ first 1) last)]
          (match (& (array-ref rows.slots i).action)
            [(Parameter type-id offset second indirect name)
              (let
                [located?
                  (and
                    (>= type-id 0)
                    (not (= offset 0))
                    (> ranges.len 0)
                    (> cfa 0))]
                (u8!
                  (&mut info.raw)
                  (cond [located? 3] [(= type-id -1) 5] [else 4]))
                (cstring! (&mut info.raw) name)
                (when
                  located?
                  (byte_le.push-u32! (&mut info.raw) (array-ref types type-id))
                  (address! info loc-id locs.raw.len 4 10)
                  (v5-locations! locs id offset second indirect cfa ranges)))]
            [_ unit]))
        (when has-params? (u8! (&mut info.raw) 0))]
      [_ unit])))

(define (v5-functions!
  [info : (&mut asm.Section)]
  [locs : (&mut asm.Section)]
  [loc-id : i64]
  [types : (& (__tl_dyn-array i64))]
  [code : (& asm.Section)]
  [id : i64]
  [rows : (& rows events.Vec)]
  [primary : i64]) : unit
  (let
    [ranges (home_ranges.new)]
    [fn : i64 -1]
    [home : i64 -1]
    [cfa-offset : i64 0]
    [cfa-register : i64 -1]
    [established? false]
    [has-params? false]
    (for [i (iterator.range 0 rows.len)]
      (let
        [row : (& rows Event) (& (array-ref rows.slots i))]
        (match (& row.action)
          [(Function _ _)
            (set! fn i)
            (set! home -1)
            (set! ranges.len 0)
            (set! cfa-offset 0)
            (set! cfa-register -1)
            (set! established? false)
            (set! has-params? false)]
          [(Parameter _ _ _ _ _) (set! has-params? true)]
          [(CfaOffset bytes) (set! cfa-offset bytes)]
          [(CfaRegister reg) (set! cfa-register reg)]
          [(Home)
            (set! established? (= cfa-register 6))
            ;; DWARF x86-64 rbp
            (when established? (set! home (asm.label-address code (& row.at))))]
          [(Leave)
            (v5-close-home!
              (&mut ranges)
              home
              (asm.label-address code (& row.at)))
            (set! home -1)]
          [(Resume)
            (when established? (set! home (asm.label-address code (& row.at))))]
          [(End)
            (when
              (>= fn 0)
              (v5-close-home!
                (&mut ranges)
                home
                (asm.label-address code (& row.at)))
              (v5-function!
                info
                locs
                loc-id
                types
                code
                id
                rows
                fn
                i
                (& ranges)
                cfa-offset
                primary
                has-params?)
              (set! fn -1))]
          [_ unit])))))

(define (v5-header!
  [info : (&mut asm.Section)]
  [debug : (& Debug)]
  [line-id : i64]) : unit
  (byte_le.push-u32! (&mut info.raw) 0)
  (byte_le.push-u16! (&mut info.raw) 5)
  (u8! (&mut info.raw) 1)
  ;; DW_UT_compile
  (u8! (&mut info.raw) 8)
  (address! info (+ line-id 2) 0 4 10)
  (u8! (&mut info.raw) 1)
  (cstring! (&mut info.raw) "TypeLisp")
  (byte_le.push-u16! (&mut info.raw) 2)
  ;; DW_LANG_C
  (cstring! (&mut info.raw) (primary-path debug))
  (cstring! (&mut info.raw) (& (comp-dir (primary-path debug))))
  (address! info line-id 0 4 10)
  (address! info (+ line-id 1) 12 4 10))

(define (generate!
  [debug : (& d Debug)]
  [image : (&mut img asm.Image)]
  [values : (&mut resolve.Values)]) : asm.Status
  (unless (or debug.lines debug.frames) (return (Ok unit)))
  (let
    [lines (asm.new-section ".debug_line" 1 0 0 -1 "")]
    [v5? (> debug.primary-file 0)]
    [ranges
      (asm.new-section
        (if v5?
          ".debug_rnglists"
          ".debug_ranges")
        1
        0
        0
        -1
        "")]
    [info (asm.new-section ".debug_info" 1 0 0 -1 "")]
    [abbrev (asm.new-section ".debug_abbrev" 1 0 0 -1 "")]
    [frames (asm.new-section ".eh_frame" 1 2 0 -1 "")]
    [locs (asm.new-section ".debug_loclists" 1 0 0 -1 "")]
    [line-id image.items.len]
    [range-id (+ line-id 1)]
    [abbrev-id (+ line-id 2)]
    [loc-id (+ line-id 3)]
    (when
      v5?
      (v5-list-header! (&mut ranges))
      (v5-list-header! (&mut locs))
      (v5-header! (&mut info) debug line-id)
      (v5-abbreviations! (&mut abbrev)))
    (let
      [types : (__tl_dyn-array i64) (__tl_make-array i64 debug.types.len)]
      (when v5? (try (v5-types! (&mut info.raw) debug (&mut types))))
      (when debug.frames (cie! (&mut frames)))
      (when debug.lines (line-header! (&mut lines.raw) debug))
      (for [i (iterator.range 0 debug.by-section.len)]
        (let
          [code : (& img asm.Section) (& (array-ref image.items.slots i))]
          [rows : (& d events.Vec) (& (array-ref debug.by-section.slots i))]
          (when
            (and
              debug.lines
              (line-program! (&mut lines) code i rows debug.primary-file))
            (if v5?
              (begin
                (u8! (&mut ranges.raw) 7)
                ;; DW_RLE_start_length
                (address! (&mut ranges) i 0 8 1)
                (leb128.push-unsigned! (&mut ranges.raw) code.size))
              (begin
                (address! (&mut ranges) i 0 8 1)
                (address! (&mut ranges) i code.size 8 1))))
          (when
            v5?
            (v5-functions!
              (&mut info)
              (&mut locs)
              loc-id
              (& types)
              code
              i
              rows
              debug.primary-file))
          (when debug.frames (try (frame-program! (&mut frames) code i rows)))))
      (when
        debug.lines
        (byte_le.set-u32! (&mut lines.raw.slots) 0 (- lines.raw.len 4))
        (if v5?
          (begin
            (u8! (&mut ranges.raw) 0)
            (v5-finish! (&mut ranges))
            (v5-finish! (&mut locs)))
          (begin
            (byte_le.push-u64! (&mut ranges.raw) 0)
            (byte_le.push-u64! (&mut ranges.raw) 0)
            (abbreviations! (&mut abbrev))
            (byte_le.push-u32! (&mut info.raw) 0)
            (byte_le.push-u16! (&mut info.raw) 4)
            (address! (&mut info) abbrev-id 0 4 10)
            (u8! (&mut info.raw) 8)
            (u8! (&mut info.raw) 1)
            (address! (&mut info) line-id 0 4 10)
            (address! (&mut info) range-id 0 4 10)
            (cstring! (&mut info.raw) (& (array-ref debug.paths.slots 0)))
            (cstring! (&mut info.raw) "TypeLisp")
            (byte_le.push-u16! (&mut info.raw) 0x8001)
            (for [i (iterator.range 0 image.table.entries.len)]
              (let
                [s : (& img sym.Symbol)
                  (& (array-ref image.table.entries.slots i))]
                (when
                  (and (= s.kind 2) (>= (array-ref values.items i).section 0))
                  (let
                    [dot (resolve.at-position image (& s.size-origin))]
                    [size
                      (try (resolve.evaluate! image values (& s.size) (& dot)))]
                    (u8! (&mut info.raw) 2)
                    (cstring! (&mut info.raw) (& s.name))
                    (u8!
                      (&mut info.raw)
                      (if (> s.binding 0)
                        1
                        0))
                    (address!
                      (&mut info)
                      (array-ref values.items i).section
                      (array-ref values.items i).offset
                      8
                      1)
                    (byte_le.push-u64! (&mut info.raw) size.offset)))))))
        (u8! (&mut info.raw) 0)
        (v5-finish! (&mut info))
        (try (asm.append-generated! image lines))
        (try (asm.append-generated! image ranges))
        (try (asm.append-generated! image abbrev))
        (when v5? (try (asm.append-generated! image locs)))
        (try (asm.append-generated! image info))))
    (when debug.frames (try (asm.append-generated! image frames)))
    (Ok unit)))