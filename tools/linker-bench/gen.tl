;; Deterministic ELF64 x86-64 relocatable object (.o) and indexed GNU archive (.a)
;; generator for the Linux x86-64 static ELF linker benchmark suite.
;;
;; usage: gen <smoke|release_medium|release_large|debug_large> <out-dir>
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap String i64) as names)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as cat)
(import stdlib.string)
(import stdlib.vector)

;; ELF64 constants
(define sht-null : i64
  0)
(define sht-progbits : i64
  1)
(define sht-symtab : i64
  2)
(define sht-strtab : i64
  3)
(define sht-rela : i64
  4)
(define sht-nobits : i64
  8)
(define sht-group : i64
  17)
(define shf-write : i64
  1)
(define shf-alloc : i64
  2)
(define shf-execinstr : i64
  4)
(define shf-merge-strings : i64
  48)
(define shf-info-link : i64
  64)
(define shf-link-order : i64
  128)
(define shf-group : i64
  512)
(define shf-tls : i64
  1024)
(define r-x86-64-64 : i64
  1)
(define r-x86-64-pc32 : i64
  2)
(define r-x86-64-plt32 : i64
  4)
(define r-x86-64-32 : i64
  10)
(define r-x86-64-32s : i64
  11)
(define r-x86-64-tpoff32 : i64
  23)
(define stb-local : i64
  0)
(define stb-global : i64
  1)
(define stt-notype : i64
  0)
(define stt-object : i64
  1)
(define stt-func : i64
  2)
(define stt-section : i64
  3)
(define stt-tls : i64
  6)

(defstruct Profile
  (name String)
  (num-objs i64)
  (num-archives i64)
  (members-per-ar i64)
  (comdat-per-obj i64)
  (num-comdat-groups i64)
  (workers i64)
  (leaves i64)
  (dead i64)
  (ptrs i64)
  (rodata-bytes i64)
  (data-bytes i64)
  (emit-dwarf bool))

(defenum ResultProfile
  (OkProfile Profile)
  (ErrProfile String))

(define (make-profile [name : (& str)]) : ResultProfile
  (cond
    [(string.eq name "smoke")
      (OkProfile (Profile "smoke" 8 1 8 2 4 4 4 4 8 512 256 false))]
    [(string.eq name "release_medium")
      (OkProfile
        (Profile "release_medium" 128 2 128 4 32 24 16 12 20 12288 4096 false))]
    [(string.eq name "release_large")
      (OkProfile
        (Profile "release_large" 512 4 256 4 64 24 16 12 20 12288 4096 false))]
    [(string.eq name "debug_large")
      (OkProfile
        (Profile "debug_large" 256 2 256 4 32 20 12 8 16 4096 1024 true))]
    [else
      (ErrProfile
        (cat.str-cat
          "unknown profile (expected smoke, release_medium, release_large, debug_large): "
          (string.copy name)))]))

(define (live-members-per-archive [p : (& Profile)]) : i64
  (let
    [n : i64 (/ (* p.members-per-ar 3) 4)]
    (if (< n 1)
      1
      n)))

(define (tls-slot-count [p : (& Profile)]) : i64
  (if (< p.num-objs 256)
    p.num-objs
    256))

(define (expected-abort-sites [p : (& Profile)]) : i64
  (+ p.num-objs (* p.num-archives (live-members-per-archive p))))

;; Deterministic SplitMix64-style constant generator
(define (mix64 [seed : u64]) : u64
  (let
    [z : u64 (+ seed (cast 11400714819323198485 : u64))]
    (set! z (* (bit-xor z (shr z 30)) (cast 13787848793156543929 : u64)))
    (set! z (* (bit-xor z (shr z 27)) (cast 10723151780598845931 : u64)))
    (bit-xor z (shr z 31))))

(define (ro-word [obj-tag : i64] [word-idx : i64]) : u64
  (mix64
    (+
      (* (cast obj-tag : u64) (cast 1000003 : u64))
      (+ (* (cast word-idx : u64) (cast 2654435761 : u64)) (cast 17 : u64)))))

(define (data-word [obj-tag : i64] [word-idx : i64]) : u64
  (mix64
    (+
      (* (cast obj-tag : u64) (cast 2000003 : u64))
      (+ (* (cast word-idx : u64) (cast 1597334677 : u64)) (cast 31 : u64)))))

(define (comdat-word [gid : i64]) : u64
  (mix64 (+ (* (cast gid : u64) (cast 918273645 : u64)) (cast 7919 : u64))))

(define (eval-leaf [acc : u64] [c : u64]) : u64
  (let
    [x : u64 (bit-xor acc c)]
    (+ x (shr x 7))))

(define (eval-comdat [acc : u64] [c : u64]) : u64
  (let
    [x : u64 (+ acc c)]
    (bit-xor x (shr x 5))))

(define (hex-u64 [v : u64]) : String
  (let
    [b : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 16)]
    [shift : i64 60]
    (while (>= shift 0)
      (let
        [nib : i64 (cast (bit-and (shr v shift) (cast 15 : u64)) : i64)]
        (buf.byte-buf-builder-push
          (&mut b)
          (cast
            (if (< nib 10)
              (+ 48 nib)
              (+ 87 nib))
            : u8)))
      (-= shift 4))
    (buf.byte-buf-builder-finish-string (& b))))

(define (pad4 [n : i64]) : String
  (let
    [s : String (string.int->string n)]
    [len : i64 (string.string-length (& s))]
    (cond
      [(= len 1) (cat.str-cat "000" s)]
      [(= len 2) (cat.str-cat "00" s)]
      [(= len 3) (cat.str-cat "0" s)]
      [else s])))

;; Symbol names (short, deterministic, collision-free)
(define (obj-entry-name [k : i64]) : String
  (cat.str-cat "oe_" (string.int->string k)))

(define (obj-leaf-name [k : i64] [m : i64]) : String
  (cat.str-cat
    (cat.str-cat "ol_" (string.int->string k))
    (cat.str-cat "_" (string.int->string m))))

(define (obj-worker-name [k : i64] [w : i64]) : String
  (cat.str-cat
    (cat.str-cat "ow_" (string.int->string k))
    (cat.str-cat "_" (string.int->string w))))

(define (obj-dead-name [k : i64] [d : i64]) : String
  (cat.str-cat
    (cat.str-cat "od_" (string.int->string k))
    (cat.str-cat "_" (string.int->string d))))

(define (ar-entry-name [a : i64] [m : i64]) : String
  (cat.str-cat
    (cat.str-cat "ae_" (string.int->string a))
    (cat.str-cat "_" (string.int->string m))))

(define (ar-leaf-name [a : i64] [m : i64] [l : i64]) : String
  (cat.str-cat
    (cat.str-cat
      (cat.str-cat "al_" (string.int->string a))
      (cat.str-cat "_" (string.int->string m)))
    (cat.str-cat "_" (string.int->string l))))

(define (ar-worker-name [a : i64] [m : i64] [w : i64]) : String
  (cat.str-cat
    (cat.str-cat
      (cat.str-cat "aw_" (string.int->string a))
      (cat.str-cat "_" (string.int->string m)))
    (cat.str-cat "_" (string.int->string w))))

(define (ar-dead-name [a : i64] [m : i64] [d : i64]) : String
  (cat.str-cat
    (cat.str-cat
      (cat.str-cat "ad_" (string.int->string a))
      (cat.str-cat "_" (string.int->string m)))
    (cat.str-cat "_" (string.int->string d))))

(define (comdat-fn-name [gid : i64]) : String
  (cat.str-cat "cf_" (string.int->string gid)))

(define (comdat-ro-name [gid : i64]) : String
  (cat.str-cat "cr_" (string.int->string gid)))

(define (tls-var-name [t : i64]) : String
  (cat.str-cat "tls_" (string.int->string t)))

;; Object builder structures
(defstruct RelaEntry
  (offset i64)
  (sym-idx i64)
  (kind i64)
  (addend i64))

(import (vector.vector RelaEntry core) as relas)

(defstruct SectionRec
  (name String)
  (sh-type i64)
  (sh-flags i64)
  (sh-link i64)
  (sh-info i64)
  (sh-align i64)
  (sh-entsize i64)
  (nobits-size i64)
  (bytes buf.ByteBufBuilder)
  (is-dwarf bool))

(import (vector.vector SectionRec core) as secvec)

(defstruct SymRec
  (name String)
  (binding i64)
  (sym-type i64)
  (other i64)
  (shndx i64)
  (value i64)
  (size i64))

(import (vector.vector SymRec core) as symvec)
(import (vector.vector i64 core) as i64vec)
(import (vector.vector String core) as strvec)

(defstruct ObjStats
  (total-bytes i64)
  (dwarf-bytes i64)
  (symbols i64)
  (relocs i64)
  (dwarf-relocs i64)
  (comdat-groups i64))

(defstruct BuiltObj
  (bytes (__tl_dyn-array u8))
  (exports strvec.Vec)
  (stats ObjStats))

(define (align-up [n : i64] [a : i64]) : i64
  (if (<= a 1)
    n
    (let
      [rem : i64 (% n a)]
      (if (= rem 0)
        n
        (+ n (- a rem))))))

(define (push-zeros! [b : (&mut buf.ByteBufBuilder)] [count : i64]) : unit
  (for [_i (iterator.range 0 count)]
    (buf.byte-buf-builder-push b (cast 0 : u8))))

(define (push-nops! [b : (&mut buf.ByteBufBuilder)] [count : i64]) : unit
  (for [_i (iterator.range 0 count)]
    (buf.byte-buf-builder-push b (cast 144 : u8))))

(define (push-b! [b : (&mut buf.ByteBufBuilder)] [v : i64]) : unit
  (buf.byte-buf-builder-push b (cast v : u8)))

(define (push-be-u32! [b : (&mut buf.ByteBufBuilder)] [v : i64]) : unit
  (push-b! b (bit-and (shr v 24) 255))
  (push-b! b (bit-and (shr v 16) 255))
  (push-b! b (bit-and (shr v 8) 255))
  (push-b! b (bit-and v 255)))

(define (push-str! [b : (&mut buf.ByteBufBuilder)] [s : (& str)]) : unit
  (let
    [n : i64 (string.string-length s)]
    (for [i (iterator.range 0 n)]
      (buf.byte-buf-builder-push b (cast (string.char-at s i) : u8)))))

(define (intern-str! [tbl : (&mut buf.ByteBufBuilder)] [s : (& str)]) : i64
  (let
    [off : i64 tbl.len]
    (push-str! tbl s)
    (push-b! tbl 0)
    off))

(define (make-sec
  [name : String]
  [sh-type : i64]
  [sh-flags : i64]
  [sh-link : i64]
  [sh-info : i64]
  [sh-align : i64]
  [sh-entsize : i64]
  [nobits-size : i64]
  [cap : i64]
  [is-dwarf : bool]) : SectionRec
  (SectionRec
    name
    sh-type
    sh-flags
    sh-link
    sh-info
    sh-align
    sh-entsize
    nobits-size
    (buf.byte-buf-builder-with-capacity cap)
    is-dwarf))

(define (encode-rela-bytes [list : (& r relas.Vec)]) : buf.ByteBufBuilder
  (let
    [out : buf.ByteBufBuilder
      (buf.byte-buf-builder-with-capacity (* list.len 24))]
    (for [i (iterator.range 0 list.len)]
      (let
        [e : (& r RelaEntry) (& (array-ref list.slots i))]
        (le.push-u64! (&mut out) e.offset)
        (le.push-u64! (&mut out) (bit-or (shl e.sym-idx 32) e.kind))
        (le.push-u64! (&mut out) e.addend)))
    out))

(define (push-shdr!
  [out : (&mut buf.ByteBufBuilder)]
  [name-off : i64]
  [sh-type : i64]
  [sh-flags : i64]
  [sh-offset : i64]
  [sh-size : i64]
  [sh-link : i64]
  [sh-info : i64]
  [sh-align : i64]
  [sh-entsize : i64]) : unit
  (le.push-u32! out name-off)
  (le.push-u32! out sh-type)
  (le.push-u64! out sh-flags)
  (le.push-u64! out 0)
  (le.push-u64! out sh-offset)
  (le.push-u64! out sh-size)
  (le.push-u32! out sh-link)
  (le.push-u32! out sh-info)
  (le.push-u64! out sh-align)
  (le.push-u64! out sh-entsize))

;; Emit leaf function (32 bytes):
;;   movq %rdi, %rax
;;   xorq ro_const(%rip), %rax
;;   movq %rax, %rdx
;;   shrq $7, %rdx
;;   addq %rdx, %rax
;;   ret + 11 NOPs
(define (emit-leaf!
  [code : (&mut buf.ByteBufBuilder)]
  [rl : (&mut relas.Vec)]
  [ro-sym : i64]
  [ro-off : i64]) : i64
  (let
    [start : i64 code.len]
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0xf8)
    (push-b! code 0x48)
    (push-b! code 0x33)
    (push-b! code 0x05)
    (relas.push-ref! rl (RelaEntry code.len ro-sym r-x86-64-pc32 (- ro-off 4)))
    (le.push-u32! code 0)
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0xc2)
    (push-b! code 0x48)
    (push-b! code 0xc1)
    (push-b! code 0xea)
    (push-b! code 0x07)
    (push-b! code 0x48)
    (push-b! code 0x01)
    (push-b! code 0xd0)
    (push-b! code 0xc3)
    (push-nops! code 11)
    start))

;; Emit COMDAT function (32 bytes):
;;   movq %rdi, %rax
;;   addq comdat_ro(%rip), %rax
;;   movq %rax, %rdx
;;   shrq $5, %rdx
;;   xorq %rdx, %rax
;;   ret + 11 NOPs
(define (emit-comdat!
  [code : (&mut buf.ByteBufBuilder)]
  [rl : (&mut relas.Vec)]
  [ro-sym : i64]) : unit
  (push-b! code 0x48)
  (push-b! code 0x89)
  (push-b! code 0xf8)
  (push-b! code 0x48)
  (push-b! code 0x03)
  (push-b! code 0x05)
  (relas.push-ref! rl (RelaEntry code.len ro-sym r-x86-64-pc32 -4))
  (le.push-u32! code 0)
  (push-b! code 0x48)
  (push-b! code 0x89)
  (push-b! code 0xc2)
  (push-b! code 0x48)
  (push-b! code 0xc1)
  (push-b! code 0xea)
  (push-b! code 0x05)
  (push-b! code 0x48)
  (push-b! code 0x31)
  (push-b! code 0xd0)
  (push-b! code 0xc3)
  (push-nops! code 11))

;; Emit one call sequence: movq %rbx,%rdi; call sym; movq %rax,%rbx (11 bytes)
(define (emit-call-acc!
  [code : (&mut buf.ByteBufBuilder)]
  [rl : (&mut relas.Vec)]
  [target-sym : i64]) : unit
  (push-b! code 0x48)
  (push-b! code 0x89)
  (push-b! code 0xdf)
  (push-b! code 0xe8)
  (relas.push-ref! rl (RelaEntry code.len target-sym r-x86-64-plt32 -4))
  (le.push-u32! code 0)
  (push-b! code 0x48)
  (push-b! code 0x89)
  (push-b! code 0xc3))

;; Emit worker function (128 bytes, 12 relocations covering all 6 kinds):
;;   PC32 (.rodata), 64 (.rodata), 32 (.rodata), 32S (.data), PC32 (.data),
;;   2x TPOFF32 (.tbss), 5x PLT32 (calls).
(define (emit-worker!
  [code : (&mut buf.ByteBufBuilder)]
  [rl : (&mut relas.Vec)]
  [ro-sym : i64]
  [data-sym : i64]
  [tls-sym : i64]
  [off1 : i64]
  [off2 : i64]
  [off3 : i64]
  [off4 : i64]
  [off5 : i64]
  [c0 : i64]
  [c1 : i64]
  [c2 : i64]
  [c3 : i64]
  [c4 : i64]) : i64
  (let
    [start : i64 code.len]
    ;; pushq %rbx; movq %rdi, %rbx
    (push-b! code 0x53)
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0xfb)
    ;; 1. xorq ro+off1(%rip), %rbx (PC32)
    (push-b! code 0x48)
    (push-b! code 0x33)
    (push-b! code 0x1d)
    (relas.push-ref! rl (RelaEntry code.len ro-sym r-x86-64-pc32 (- off1 4)))
    (le.push-u32! code 0)
    ;; 2. movabsq $ro+off2, %rdx (R_X86_64_64); addq (%rdx), %rbx
    (push-b! code 0x48)
    (push-b! code 0xba)
    (relas.push-ref! rl (RelaEntry code.len ro-sym r-x86-64-64 off2))
    (le.push-u64! code 0)
    (push-b! code 0x48)
    (push-b! code 0x03)
    (push-b! code 0x1a)
    ;; 3. movl $ro+off3, %edx (R_X86_64_32); xorq (%rdx), %rbx
    (push-b! code 0xba)
    (relas.push-ref! rl (RelaEntry code.len ro-sym r-x86-64-32 off3))
    (le.push-u32! code 0)
    (push-b! code 0x48)
    (push-b! code 0x33)
    (push-b! code 0x1a)
    ;; 4. movq $data+off4, %rdx (R_X86_64_32S); addq (%rdx), %rbx
    (push-b! code 0x48)
    (push-b! code 0xc7)
    (push-b! code 0xc2)
    (relas.push-ref! rl (RelaEntry code.len data-sym r-x86-64-32s off4))
    (le.push-u32! code 0)
    (push-b! code 0x48)
    (push-b! code 0x03)
    (push-b! code 0x1a)
    ;; 5. xorq data+off5(%rip), %rbx (PC32)
    (push-b! code 0x48)
    (push-b! code 0x33)
    (push-b! code 0x1d)
    (relas.push-ref! rl (RelaEntry code.len data-sym r-x86-64-pc32 (- off5 4)))
    (le.push-u32! code 0)
    ;; 6. addq %rbx, %fs:tls@tpoff; xorq %fs:tls@tpoff, %rbx (2x TPOFF32)
    (push-b! code 0x64)
    (push-b! code 0x48)
    (push-b! code 0x01)
    (push-b! code 0x1c)
    (push-b! code 0x25)
    (relas.push-ref! rl (RelaEntry code.len tls-sym r-x86-64-tpoff32 0))
    (le.push-u32! code 0)
    (push-b! code 0x64)
    (push-b! code 0x48)
    (push-b! code 0x33)
    (push-b! code 0x1c)
    (push-b! code 0x25)
    (relas.push-ref! rl (RelaEntry code.len tls-sym r-x86-64-tpoff32 0))
    (le.push-u32! code 0)
    ;; 7. 5x PLT32 calls
    (emit-call-acc! code rl c0)
    (emit-call-acc! code rl c1)
    (emit-call-acc! code rl c2)
    (emit-call-acc! code rl c3)
    (emit-call-acc! code rl c4)
    ;; movq %rbx, %rax; popq %rbx; ret; 1 NOP -> 128 bytes
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0xd8)
    (push-b! code 0x5b)
    (push-b! code 0xc3)
    (push-b! code 0x90)
    start))

;; Emit dead function (32 bytes, 3 relocs: PC32, 32S, PLT32) for --gc-sections testing
(define (emit-dead!
  [code : (&mut buf.ByteBufBuilder)]
  [rl : (&mut relas.Vec)]
  [ro-sym : i64]
  [data-sym : i64]
  [leaf-sym : i64]
  [off : i64]) : i64
  (let
    [start : i64 code.len]
    (push-b! code 0x48)
    (push-b! code 0x8b)
    (push-b! code 0x05)
    (relas.push-ref! rl (RelaEntry code.len ro-sym r-x86-64-pc32 (- off 4)))
    (le.push-u32! code 0)
    (push-b! code 0x48)
    (push-b! code 0xc7)
    (push-b! code 0xc2)
    (relas.push-ref! rl (RelaEntry code.len data-sym r-x86-64-32s 0))
    (le.push-u32! code 0)
    (push-b! code 0x48)
    (push-b! code 0x03)
    (push-b! code 0x02)
    (push-b! code 0xe8)
    (relas.push-ref! rl (RelaEntry code.len leaf-sym r-x86-64-plt32 -4))
    (le.push-u32! code 0)
    (push-b! code 0xc3)
    (push-nops! code 9)
    start))

;; Emit _tl_start in obj_0000.o
(define (emit-tl-start!
  [code : (&mut buf.ByteBufBuilder)]
  [rl : (&mut relas.Vec)]
  [entry-syms : (& i64vec.Vec)]
  [sym-abort-start : i64]
  [sym-abort-stop : i64]
  [sym-hex : i64]
  [sym-outbuf : i64]
  [expected-abort-bytes : i64]) : i64
  (let
    [start : i64 code.len]
    ;; andq $-16, %rsp
    (push-b! code 0x48)
    (push-b! code 0x83)
    (push-b! code 0xe4)
    (push-b! code 0xf0)
    ;; mmap(0, 4096, 3, 0x22, -1, 0) -> syscall 9
    (push-b! code 0xb8)
    (le.push-u32! code 9)
    (push-b! code 0x31)
    (push-b! code 0xff)
    (push-b! code 0xbe)
    (le.push-u32! code 4096)
    (push-b! code 0xba)
    (le.push-u32! code 3)
    (push-b! code 0x41)
    (push-b! code 0xba)
    (le.push-u32! code 34)
    (push-b! code 0x49)
    (push-b! code 0xc7)
    (push-b! code 0xc0)
    (le.push-u32! code -1)
    (push-b! code 0x45)
    (push-b! code 0x31)
    (push-b! code 0xc9)
    (push-b! code 0x0f)
    (push-b! code 0x05)
    ;; addq $4080, %rax; movq %rax, (%rax)
    (push-b! code 0x48)
    (push-b! code 0x05)
    (le.push-u32! code 4080)
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0x00)
    ;; arch_prctl(ARCH_SET_FS=0x1002, rax) -> syscall 158
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0xc6)
    (push-b! code 0xbf)
    (le.push-u32! code 4098)
    (push-b! code 0xb8)
    (le.push-u32! code 158)
    (push-b! code 0x0f)
    (push-b! code 0x05)
    ;; movabsq $0x123456789abcdef0, %rbx
    (push-b! code 0x48)
    (push-b! code 0xbb)
    (le.push-u64! code 1311768467463790320)
    ;; Call every direct object entry oe_0 .. oe_(N-1)
    (for [i (iterator.range 0 entry-syms.len)]
      (emit-call-acc! code rl (array-ref entry-syms.slots i)))
    ;; tl_abort_sites span check:
    ;; leaq __start_tl_abort_sites(%rip), %rsi
    (push-b! code 0x48)
    (push-b! code 0x8d)
    (push-b! code 0x35)
    (relas.push-ref! rl (RelaEntry code.len sym-abort-start r-x86-64-pc32 -4))
    (le.push-u32! code 0)
    ;; leaq __stop_tl_abort_sites(%rip), %rdx
    (push-b! code 0x48)
    (push-b! code 0x8d)
    (push-b! code 0x15)
    (relas.push-ref! rl (RelaEntry code.len sym-abort-stop r-x86-64-pc32 -4))
    (le.push-u32! code 0)
    ;; subq %rsi, %rdx; movabsq $expected-abort-bytes, %rcx; cmpq %rcx, %rdx; je +12
    (push-b! code 0x48)
    (push-b! code 0x29)
    (push-b! code 0xf2)
    (push-b! code 0x48)
    (push-b! code 0xb9)
    (le.push-u64! code expected-abort-bytes)
    (push-b! code 0x48)
    (push-b! code 0x39)
    (push-b! code 0xca)
    (push-b! code 0x74)
    (push-b! code 0x0c)
    ;; exit(92) if tl_abort_sites span mismatch (12 bytes)
    (push-b! code 0xb8)
    (le.push-u32! code 60)
    (push-b! code 0xbf)
    (le.push-u32! code 92)
    (push-b! code 0x0f)
    (push-b! code 0x05)
    ;; xorq %rdx, %rbx
    (push-b! code 0x48)
    (push-b! code 0x31)
    (push-b! code 0xd3)
    ;; leaq out_buf(%rip), %rsi
    (push-b! code 0x48)
    (push-b! code 0x8d)
    (push-b! code 0x35)
    (relas.push-ref! rl (RelaEntry code.len sym-outbuf r-x86-64-pc32 -4))
    (le.push-u32! code 0)
    ;; leaq hex_digits(%rip), %r8
    (push-b! code 0x4c)
    (push-b! code 0x8d)
    (push-b! code 0x05)
    (relas.push-ref! rl (RelaEntry code.len sym-hex r-x86-64-pc32 -4))
    (le.push-u32! code 0)
    ;; "ok "
    (push-b! code 0xc6)
    (push-b! code 0x06)
    (push-b! code 0x6f)
    (push-b! code 0xc6)
    (push-b! code 0x46)
    (push-b! code 0x01)
    (push-b! code 0x6b)
    (push-b! code 0xc6)
    (push-b! code 0x46)
    (push-b! code 0x02)
    (push-b! code 0x20)
    ;; xorl %ecx, %ecx
    (push-b! code 0x31)
    (push-b! code 0xc9)
    ;; .hex_loop (28 bytes):
    ;; rolq $4, %rbx; movq %rbx,%rax; andl $15,%eax
    (push-b! code 0x48)
    (push-b! code 0xc1)
    (push-b! code 0xc3)
    (push-b! code 0x04)
    (push-b! code 0x48)
    (push-b! code 0x89)
    (push-b! code 0xd8)
    (push-b! code 0x83)
    (push-b! code 0xe0)
    (push-b! code 0x0f)
    ;; movzbl (%r8,%rax,1), %edx
    (push-b! code 0x41)
    (push-b! code 0x0f)
    (push-b! code 0xb6)
    (push-b! code 0x14)
    (push-b! code 0x00)
    ;; movb %dl, 3(%rsi,%rcx,1)
    (push-b! code 0x88)
    (push-b! code 0x54)
    (push-b! code 0x0e)
    (push-b! code 0x03)
    ;; incq %rcx; cmpq $16, %rcx; jb .hex_loop (-28 = 0xe4)
    (push-b! code 0x48)
    (push-b! code 0xff)
    (push-b! code 0xc1)
    (push-b! code 0x48)
    (push-b! code 0x83)
    (push-b! code 0xf9)
    (push-b! code 0x10)
    (push-b! code 0x72)
    (push-b! code 0xe4)
    ;; movb $'\n', 19(%rsi)
    (push-b! code 0xc6)
    (push-b! code 0x46)
    (push-b! code 0x13)
    (push-b! code 0x0a)
    ;; write(1, out_buf, 20)
    (push-b! code 0xb8)
    (le.push-u32! code 1)
    (push-b! code 0xbf)
    (le.push-u32! code 1)
    (push-b! code 0xba)
    (le.push-u32! code 20)
    (push-b! code 0x0f)
    (push-b! code 0x05)
    ;; exit(42)
    (push-b! code 0xb8)
    (le.push-u32! code 60)
    (push-b! code 0xbf)
    (le.push-u32! code 42)
    (push-b! code 0x0f)
    (push-b! code 0x05)
    start))

;; Helper: get-or-add an external undefined global symbol
(define (intern-undef-sym!
  [globals : (&mut symvec.Vec)]
  [umap : (&mut names.Map)]
  [name : String]
  [sym-type : i64]) : i64
  (let
    [found : i64 (names.lookup-value-or (names.get-borrowed umap (& name)) -1)]
    (when (>= found 0) (return found))
    (let
      [idx : i64 globals.len]
      (names.insert-ref! umap (string.copy (& name)) idx)
      (symvec.push-ref! globals (SymRec name stb-global sym-type 0 0 0 0))
      idx)))

;; Finalize and serialize one ELF64 ET_REL object.
;; Global symbol indices stored in relocations are encoded as (+ local-base global-idx)
;; when >= local-base, so callers build locals first, then fix local-base = locals.len
;; BEFORE adding global symbols and relocations!
(define (serialize-elf
  [secs : (&mut s secvec.Vec)]
  [locals : (& l symvec.Vec)]
  [globals : (& g symvec.Vec)]
  [group-sig-global-idxs : (& i64vec.Vec)]
  [group-sec-idxs : (& i64vec.Vec)]
  [total-relocs : i64]
  [dwarf-relocs : i64]
  [comdat-count : i64]) : BuiltObj
  (let
    [symtab-idx : i64 secs.len]
    [strtab-idx : i64 (+ symtab-idx 1)]
    [shstrtab-idx : i64 (+ symtab-idx 2)]
    [first-global : i64 locals.len]
    [strtab : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 4096)]
    [symtab : buf.ByteBufBuilder
      (buf.byte-buf-builder-with-capacity (* (+ locals.len globals.len) 24))]
    [shstrtab : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 1024)]
    [exports : strvec.Vec (strvec.new)]
    ;; Patch sh-link of all SHT_RELA sections to symtab-idx, and SHT_GROUP sh-link/sh-info
    (for [i (iterator.range 0 secs.len)]
      (when
        (= (array-ref secs.slots i).sh-type sht-rela)
        (set! (array-ref secs.slots i).sh-link symtab-idx)))
    (for [gi (iterator.range 0 group-sec-idxs.len)]
      (let
        [sec-i : i64 (array-ref group-sec-idxs.slots gi)]
        [sig-g : i64 (array-ref group-sig-global-idxs.slots gi)]
        (set! (array-ref secs.slots sec-i).sh-link symtab-idx)
        (set! (array-ref secs.slots sec-i).sh-info (+ first-global sig-g))))
    ;; Build .strtab and .symtab
    (push-b! (&mut strtab) 0)
    (for [i (iterator.range 0 locals.len)]
      (let
        [sym : (& l SymRec) (& (array-ref locals.slots i))]
        [noff : i64
          (if (= (string.string-length (& sym.name)) 0)
            0
            (intern-str! (&mut strtab) (& sym.name)))]
        (le.push-u32! (&mut symtab) noff)
        (push-b! (&mut symtab) (bit-or (shl sym.binding 4) sym.sym-type))
        (push-b! (&mut symtab) sym.other)
        (le.push-u16! (&mut symtab) sym.shndx)
        (le.push-u64! (&mut symtab) sym.value)
        (le.push-u64! (&mut symtab) sym.size)))
    (for [i (iterator.range 0 globals.len)]
      (let
        [sym : (& g SymRec) (& (array-ref globals.slots i))]
        [noff : i64
          (if (= (string.string-length (& sym.name)) 0)
            0
            (intern-str! (&mut strtab) (& sym.name)))]
        (when
          (and (> sym.shndx 0) (> (string.string-length (& sym.name)) 0))
          (strvec.push-ref! (&mut exports) (string.copy (& sym.name))))
        (le.push-u32! (&mut symtab) noff)
        (push-b! (&mut symtab) (bit-or (shl sym.binding 4) sym.sym-type))
        (push-b! (&mut symtab) sym.other)
        (le.push-u16! (&mut symtab) sym.shndx)
        (le.push-u64! (&mut symtab) sym.value)
        (le.push-u64! (&mut symtab) sym.size)))
    ;; Append .symtab, .strtab, .shstrtab placeholders
    (secvec.push-ref!
      secs
      (SectionRec
        ".symtab"
        sht-symtab
        0
        strtab-idx
        first-global
        8
        24
        0
        symtab
        false))
    (secvec.push-ref!
      secs
      (SectionRec ".strtab" sht-strtab 0 0 0 1 0 0 strtab false))
    ;; Build .shstrtab over all sections including itself
    (push-b! (&mut shstrtab) 0)
    (let
      [total-secs : i64 (+ secs.len 1)]
      [name-offs : (__tl_dyn-array i64) (__tl_make-array i64 total-secs)]
      [file-offs : (__tl_dyn-array i64) (__tl_make-array i64 total-secs)]
      [sh-sizes : (__tl_dyn-array i64) (__tl_make-array i64 total-secs)]
      [dwarf-bytes : i64 0]
      (for [i (iterator.range 1 secs.len)]
        (set!
          (array-ref name-offs i)
          (intern-str! (&mut shstrtab) (& (array-ref secs.slots i).name))))
      (set!
        (array-ref name-offs shstrtab-idx)
        (intern-str! (&mut shstrtab) ".shstrtab"))
      (secvec.push-ref!
        secs
        (SectionRec ".shstrtab" sht-strtab 0 0 0 1 0 0 shstrtab false))
      ;; Layout section offsets starting after 64-byte ELF header
      (let
        [cursor : i64 64]
        (for [i (iterator.range 1 secs.len)]
          (let
            [sec : (& s SectionRec) (& (array-ref secs.slots i))]
            (set! cursor (align-up cursor sec.sh-align))
            (set! (array-ref file-offs i) cursor)
            (if (= sec.sh-type sht-nobits)
              (set! (array-ref sh-sizes i) sec.nobits-size)
              (begin
                (set! (array-ref sh-sizes i) sec.bytes.len)
                (+= cursor sec.bytes.len)
                (when sec.is-dwarf (+= dwarf-bytes sec.bytes.len))))))
        (let
          [shoff : i64 (align-up cursor 8)]
          [total-size : i64 (+ shoff (* secs.len 64))]
          [out : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity total-size)]
          ;; ELF64 ET_REL x86-64 header (64 bytes)
          (push-b! (&mut out) 0x7f)
          (push-b! (&mut out) 0x45)
          (push-b! (&mut out) 0x4c)
          (push-b! (&mut out) 0x46)
          (push-b! (&mut out) 2)
          (push-b! (&mut out) 1)
          (push-b! (&mut out) 1)
          (push-b! (&mut out) 0)
          (push-zeros! (&mut out) 8)
          (le.push-u16! (&mut out) 1)
          (le.push-u16! (&mut out) 62)
          (le.push-u32! (&mut out) 1)
          (le.push-u64! (&mut out) 0)
          (le.push-u64! (&mut out) 0)
          (le.push-u64! (&mut out) shoff)
          (le.push-u32! (&mut out) 0)
          (le.push-u16! (&mut out) 64)
          (le.push-u16! (&mut out) 0)
          (le.push-u16! (&mut out) 0)
          (le.push-u16! (&mut out) 64)
          (le.push-u16! (&mut out) secs.len)
          (le.push-u16! (&mut out) shstrtab-idx)
          ;; Write section payloads
          (for [i (iterator.range 1 secs.len)]
            (let
              [sec : (& s SectionRec) (& (array-ref secs.slots i))]
              (unless
                (= sec.sh-type sht-nobits)
                (let
                  [pad : i64 (- (array-ref file-offs i) out.len)]
                  (when (> pad 0) (push-zeros! (&mut out) pad))
                  (buf.byte-buf-builder-append-array-range
                    (&mut out)
                    (& sec.bytes.slots)
                    0
                    sec.bytes.len)))))
          ;; Pad to shoff and write section headers
          (let
            [sh-pad : i64 (- shoff out.len)]
            (when (> sh-pad 0) (push-zeros! (&mut out) sh-pad)))
          (push-zeros! (&mut out) 64)
          (for [i (iterator.range 1 secs.len)]
            (let
              [sec : (& s SectionRec) (& (array-ref secs.slots i))]
              (push-shdr!
                (&mut out)
                (array-ref name-offs i)
                sec.sh-type
                sec.sh-flags
                (array-ref file-offs i)
                (array-ref sh-sizes i)
                sec.sh-link
                sec.sh-info
                sec.sh-align
                sec.sh-entsize)))
          (BuiltObj
            (buf.byte-buf-builder-finish-array (& out))
            exports
            (ObjStats
              out.len
              dwarf-bytes
              (+ locals.len globals.len)
              total-relocs
              dwarf-relocs
              comdat-count)))))))

;; Build one object:
;;   is-archive = false -> direct object k in 0..p.num-objs-1 (obj-tag = k + 1)
;;   is-archive = true  -> archive a_idx member m_idx (obj-tag = p.num-objs + 1 + a_idx * p.members-per-ar + m_idx)
(define (build-unit
  [p : (& Profile)]
  [is-archive : bool]
  [obj-k : i64]
  [ar-idx : i64]
  [mem-idx : i64]) : BuiltObj
  (let
    [obj-tag : i64
      (if is-archive
        (+ (+ p.num-objs 1) (+ (* ar-idx p.members-per-ar) mem-idx))
        (+ obj-k 1))]
    [is-root : bool (and (not is-archive) (= obj-k 0))]
    [num-tls : i64 (tls-slot-count p)]
    [defines-tls : bool (and (not is-archive) (< obj-k num-tls))]
    [tls-slot-id : i64 (% (- obj-tag 1) num-tls)]
    [g-count : i64
      (if is-archive
        (/ p.comdat-per-obj 2)
        p.comdat-per-obj)]
    [secs : secvec.Vec (secvec.new)]
    [locals : symvec.Vec (symvec.new)]
    [globals : symvec.Vec (symvec.new)]
    [umap : names.Map (names.with-capacity 64)]
    [group-sec-idxs : i64vec.Vec (i64vec.new)]
    [group-sig-global-idxs : i64vec.Vec (i64vec.new)]
    [total-relocs : i64 0]
    [dwarf-relocs : i64 0]
    ;; Section 0: SHT_NULL
    (secvec.push-ref! (&mut secs) (make-sec "" sht-null 0 0 0 0 0 0 0 false))
    ;; Sections 1..g-count: SHT_GROUP placeholders (MUST precede member sections!)
    (for [ci (iterator.range 0 g-count)]
      (i64vec.push-ref! (&mut group-sec-idxs) secs.len)
      (secvec.push-ref!
        (&mut secs)
        (make-sec ".group" sht-group 0 0 0 4 4 0 16 false)))
    ;; Precompute fixed section indices for core sections (after group headers & COMDAT members)
    ;; Each COMDAT group has 3 member sections: .text.comdat_G, .rodata.comdat_G, .rela.text.comdat_G
    (let
      [comdat-base-sec : i64 secs.len]
      [core-base : i64 (+ comdat-base-sec (* g-count 3))]
      [sec-entry : i64 core-base]
      [sec-abort : i64 (+ core-base 1)]
      [sec-workers : i64 (+ core-base 2)]
      [sec-leaves : i64 (+ core-base 3)]
      [sec-dead : i64 (+ core-base 4)]
      [sec-rodata : i64 (+ core-base 5)]
      [sec-roptrs : i64 (+ core-base 6)]
      [sec-data : i64 (+ core-base 7)]
      [sec-bss : i64 (+ core-base 8)]
      [sec-tbss : i64
        (if defines-tls
          (+ core-base 9)
          -1)]
      ;; Build local symbols FIRST so first-global is exact before emitting relocations!
      ;; Local symbol indices:
      ;;   0: null
      ;;   1: STT_SECTION .rodata
      ;;   2: STT_SECTION .data
      ;;   3: STT_SECTION .text.workers
      ;;   4: STT_SECTION .text.leaves
      ;;   5: STT_SECTION .rodata.ptrs
      ;;   6: STT_SECTION .bss
      ;;   7..(7+g-count-1): STT_SECTION .rodata.comdat_<c>
      ;;   (7+g-count)..(7+g-count+p.workers-1): local worker functions (first half local, or all local!)
      [sym-sec-ro : i64 1]
      [sym-sec-data : i64 2]
      [sym-sec-workers : i64 3]
      [sym-sec-roptrs : i64 5]
      [sym-sec-bss : i64 6]
      [sym-comdat-ro-base : i64 7]
      [sym-hex-local : i64 (+ 7 g-count)]
      [local-worker-base : i64
        (if is-root
          (+ sym-hex-local 1)
          sym-hex-local)]
      [local-workers-count : i64 (/ p.workers 2)]
      [global-workers-count : i64 (- p.workers local-workers-count)]
      ;; Local symbol 0: null
      (symvec.push-ref! (&mut locals) (SymRec "" stb-local stt-notype 0 0 0 0))
      (symvec.push-ref!
        (&mut locals)
        (SymRec "" stb-local stt-section 0 sec-rodata 0 0))
      (symvec.push-ref!
        (&mut locals)
        (SymRec "" stb-local stt-section 0 sec-data 0 0))
      (symvec.push-ref!
        (&mut locals)
        (SymRec "" stb-local stt-section 0 sec-workers 0 0))
      (symvec.push-ref!
        (&mut locals)
        (SymRec "" stb-local stt-section 0 sec-leaves 0 0))
      (symvec.push-ref!
        (&mut locals)
        (SymRec "" stb-local stt-section 0 sec-roptrs 0 0))
      (symvec.push-ref!
        (&mut locals)
        (SymRec "" stb-local stt-section 0 sec-bss 0 0))
      (for [ci (iterator.range 0 g-count)]
        (let
          [ro-sec : i64 (+ (+ comdat-base-sec (* ci 3)) 1)]
          (symvec.push-ref!
            (&mut locals)
            (SymRec "" stb-local stt-section 0 ro-sec 0 0))))
      (when
        is-root
        (symvec.push-ref!
          (&mut locals)
          (SymRec "hex_digits" stb-local stt-object 0 sec-rodata 0 16)))
      ;; First half of workers as local symbols in .text.workers (each worker is 128 bytes)
      (for [w (iterator.range 0 local-workers-count)]
        (let
          [wname : String
            (if is-archive
              (ar-worker-name ar-idx mem-idx w)
              (obj-worker-name obj-k w))]
          (symvec.push-ref!
            (&mut locals)
            (SymRec wname stb-local stt-func 0 sec-workers (* w 128) 128))))
      ;; Reserve 4 local DWARF section symbols before fixing first-global.
      (let
        [sym-dwarf-base : i64 locals.len]
        (when
          p.emit-dwarf
          (symvec.push-ref!
            (&mut locals)
            (SymRec "" stb-local stt-section 0 0 0 0))
          (symvec.push-ref!
            (&mut locals)
            (SymRec "" stb-local stt-section 0 0 0 0))
          (symvec.push-ref!
            (&mut locals)
            (SymRec "" stb-local stt-section 0 0 0 0))
          (symvec.push-ref!
            (&mut locals)
            (SymRec "" stb-local stt-section 0 0 0 0)))
        (let
          [first-global : i64 locals.len]
          [comdat-fn-syms : i64vec.Vec (i64vec.new)]
          [ro-words : i64 (/ p.rodata-bytes 8)]
          [data-words : i64 (/ p.data-bytes 8)]
          [ro-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity p.rodata-bytes)]
          [data-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity p.data-bytes)]
          [leaves-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity (* p.leaves 32))]
          [leaves-relas : relas.Vec (relas.new)]
          [workers-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity (* p.workers 128))]
          [workers-relas : relas.Vec (relas.new)]
          [dead-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity (* p.dead 32))]
          [dead-relas : relas.Vec (relas.new)]
          [roptrs-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity (* p.ptrs 8))]
          [roptrs-relas : relas.Vec (relas.new)]
          [entry-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity 512)]
          [entry-relas : relas.Vec (relas.new)]
          [abort-buf : buf.ByteBufBuilder
            (buf.byte-buf-builder-with-capacity 16)]
          [abort-relas : relas.Vec (relas.new)]
          [entry-gidx : i64 0]
          [entry-sym : i64 0]
          [global-worker-base : i64 0]
          [leaf-sym-base : i64 0]
          [tls-sym : i64 0]
          ;; Build COMDAT member sections & COMDAT global symbols
          (for [ci (iterator.range 0 g-count)]
            (let
              [gid : i64 (% (+ (- obj-tag 1) ci) p.num-comdat-groups)]
              [text-sec : i64 (+ comdat-base-sec (* ci 3))]
              [ro-sec : i64 (+ text-sec 1)]
              [rela-sec : i64 (+ text-sec 2)]
              [grp-sec : i64 (array-ref group-sec-idxs.slots ci)]
              [fn-gidx : i64 globals.len]
              [fn-sym : i64 (+ first-global fn-gidx)]
              [c-code : buf.ByteBufBuilder
                (buf.byte-buf-builder-with-capacity 32)]
              [c-ro : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 8)]
              [c-relas : relas.Vec (relas.new)]
              (i64vec.push-ref! (&mut group-sig-global-idxs) fn-gidx)
              (i64vec.push-ref! (&mut comdat-fn-syms) fn-sym)
              (symvec.push-ref!
                (&mut globals)
                (SymRec
                  (comdat-fn-name gid)
                  stb-global
                  stt-func
                  0
                  text-sec
                  0
                  32))
              (names.insert-ref! (&mut umap) (comdat-fn-name gid) fn-gidx)
              (symvec.push-ref!
                (&mut globals)
                (SymRec (comdat-ro-name gid) stb-global stt-object 0 ro-sec 0 8))
              ;; Populate SHT_GROUP payload: GRP_COMDAT(1), text-sec, ro-sec, rela-sec
              (le.push-u32! (&mut (array-ref secs.slots grp-sec).bytes) 1)
              (le.push-u32!
                (&mut (array-ref secs.slots grp-sec).bytes)
                text-sec)
              (le.push-u32! (&mut (array-ref secs.slots grp-sec).bytes) ro-sec)
              (le.push-u32!
                (&mut (array-ref secs.slots grp-sec).bytes)
                rela-sec)
              ;; Emit COMDAT rodata + code + rela
              (le.push-u64! (&mut c-ro) (cast (comdat-word gid) : i64))
              (emit-comdat!
                (&mut c-code)
                (&mut c-relas)
                (+ sym-comdat-ro-base ci))
              (+= total-relocs c-relas.len)
              (secvec.push-ref!
                (&mut secs)
                (SectionRec
                  (cat.str-cat ".text.comdat_" (string.int->string gid))
                  sht-progbits
                  (bit-or (bit-or shf-alloc shf-execinstr) shf-group)
                  0
                  0
                  16
                  0
                  0
                  c-code
                  false))
              (secvec.push-ref!
                (&mut secs)
                (SectionRec
                  (cat.str-cat ".rodata.comdat_" (string.int->string gid))
                  sht-progbits
                  (bit-or shf-alloc shf-group)
                  0
                  0
                  8
                  0
                  0
                  c-ro
                  false))
              (secvec.push-ref!
                (&mut secs)
                (SectionRec
                  (cat.str-cat ".rela.text.comdat_" (string.int->string gid))
                  sht-rela
                  (bit-or shf-info-link shf-group)
                  -1
                  text-sec
                  8
                  24
                  0
                  (encode-rela-bytes (& c-relas))
                  false))))
          ;; Define global symbols for this unit's entry, second half of workers, leaves, dead fns, TLS
          (set! entry-gidx globals.len)
          (set! entry-sym (+ first-global entry-gidx))
          (let
            [entry-name : String
              (if is-archive
                (ar-entry-name ar-idx mem-idx)
                (obj-entry-name obj-k))]
            (symvec.push-ref!
              (&mut globals)
              (SymRec
                (string.copy (& entry-name))
                stb-global
                stt-func
                0
                sec-entry
                0
                0))
            (names.insert-ref! (&mut umap) entry-name entry-gidx))
          ;; Global workers (second half)
          (set! global-worker-base (+ first-global globals.len))
          (for [gw (iterator.range 0 global-workers-count)]
            (let
              [w : i64 (+ local-workers-count gw)]
              [wname : String
                (if is-archive
                  (ar-worker-name ar-idx mem-idx w)
                  (obj-worker-name obj-k w))]
              (names.insert-ref!
                (&mut umap)
                (string.copy (& wname))
                globals.len)
              (symvec.push-ref!
                (&mut globals)
                (SymRec wname stb-global stt-func 0 sec-workers (* w 128) 128))))
          ;; Global leaves (each 32 bytes in .text.leaves)
          (set! leaf-sym-base (+ first-global globals.len))
          (for [l (iterator.range 0 p.leaves)]
            (let
              [lname : String
                (if is-archive
                  (ar-leaf-name ar-idx mem-idx l)
                  (obj-leaf-name obj-k l))]
              (names.insert-ref!
                (&mut umap)
                (string.copy (& lname))
                globals.len)
              (symvec.push-ref!
                (&mut globals)
                (SymRec lname stb-global stt-func 0 sec-leaves (* l 32) 32))))
          ;; Global dead functions (each 32 bytes in .text.dead)
          (for [d (iterator.range 0 p.dead)]
            (let
              [dname : String
                (if is-archive
                  (ar-dead-name ar-idx mem-idx d)
                  (obj-dead-name obj-k d))]
              (names.insert-ref!
                (&mut umap)
                (string.copy (& dname))
                globals.len)
              (symvec.push-ref!
                (&mut globals)
                (SymRec dname stb-global stt-func 0 sec-dead (* d 32) 32))))
          ;; TLS symbol: defined in .tbss if defines-tls, else undefined external STT_TLS
          (set!
            tls-sym
            (if defines-tls
              (let
                [gidx : i64 globals.len]
                [tname : String (tls-var-name tls-slot-id)]
                (names.insert-ref! (&mut umap) (string.copy (& tname)) gidx)
                (symvec.push-ref!
                  (&mut globals)
                  (SymRec tname stb-global stt-tls 0 sec-tbss 0 8))
                (+ first-global gidx))
              (+
                first-global
                (intern-undef-sym!
                  (&mut globals)
                  (&mut umap)
                  (tls-var-name tls-slot-id)
                  stt-tls))))
          ;; Populate .rodata and .data buffers
          ;; In obj_0000.o, first 16 bytes of .rodata are "0123456789abcdef"
          (if is-root
            (begin
              (buf.byte-buf-builder-append-string
                (&mut ro-buf)
                "0123456789abcdef")
              (for [wi (iterator.range 2 ro-words)]
                (le.push-u64! (&mut ro-buf) (cast (ro-word obj-tag wi) : i64))))
            (for [wi (iterator.range 0 ro-words)]
              (le.push-u64! (&mut ro-buf) (cast (ro-word obj-tag wi) : i64))))
          (for [wi (iterator.range 0 data-words)]
            (le.push-u64! (&mut data-buf) (cast (data-word obj-tag wi) : i64)))
          ;; Build .text.leaves (p.leaves * 32 bytes)
          (for [l (iterator.range 0 p.leaves)]
            (let
              [wi : i64 (+ 2 (% l (- ro-words 2)))]
              (emit-leaf!
                (&mut leaves-buf)
                (&mut leaves-relas)
                sym-sec-ro
                (* wi 8))))
          ;; Build .text.workers (p.workers * 128 bytes)
          (for [w (iterator.range 0 p.workers)]
            (let
              [wi1 : i64 (+ 2 (% (+ (* w 3) 0) (- ro-words 2)))]
              [wi2 : i64 (+ 2 (% (+ (* w 3) 1) (- ro-words 2)))]
              [wi3 : i64 (+ 2 (% (+ (* w 3) 2) (- ro-words 2)))]
              [di4 : i64 (% (+ (* w 2) 0) data-words)]
              [di5 : i64 (% (+ (* w 2) 1) data-words)]
              [c0 : i64 (+ leaf-sym-base (% w p.leaves))]
              [peer1 : i64 (% (+ obj-tag w) p.num-objs)]
              [peer2 : i64 (% (+ obj-tag (+ w 1)) p.num-objs)]
              [peer3 : i64 (% (+ obj-tag (+ w 2)) p.num-objs)]
              [leaf1 : i64 (% w p.leaves)]
              [leaf2 : i64 (% (+ w 1) p.leaves)]
              [leaf3 : i64 (% (+ w 2) p.leaves)]
              [c1 : i64
                (+
                  first-global
                  (intern-undef-sym!
                    (&mut globals)
                    (&mut umap)
                    (obj-leaf-name peer1 leaf1)
                    stt-func))]
              [c2 : i64
                (+
                  first-global
                  (intern-undef-sym!
                    (&mut globals)
                    (&mut umap)
                    (obj-leaf-name peer2 leaf2)
                    stt-func))]
              [c3 : i64
                (+
                  first-global
                  (intern-undef-sym!
                    (&mut globals)
                    (&mut umap)
                    (obj-leaf-name peer3 leaf3)
                    stt-func))]
              [c4 : i64
                (if (> g-count 0)
                  (array-ref comdat-fn-syms.slots (% w g-count))
                  (+
                    first-global
                    (intern-undef-sym!
                      (&mut globals)
                      (&mut umap)
                      (comdat-fn-name (% (+ obj-tag w) p.num-comdat-groups))
                      stt-func)))]
              (emit-worker!
                (&mut workers-buf)
                (&mut workers-relas)
                sym-sec-ro
                sym-sec-data
                tls-sym
                (* wi1 8)
                (* wi2 8)
                (* wi3 8)
                (* di4 8)
                (* di5 8)
                c0
                c1
                c2
                c3
                c4)))
          ;; Build .text.dead (p.dead * 32 bytes)
          (for [d (iterator.range 0 p.dead)]
            (let
              [wi : i64 (+ 2 (% d (- ro-words 2)))]
              [target-leaf : i64 (+ leaf-sym-base (% d p.leaves))]
              (emit-dead!
                (&mut dead-buf)
                (&mut dead-relas)
                sym-sec-ro
                sym-sec-data
                target-leaf
                (* wi 8))))
          ;; Build .rodata.ptrs (p.ptrs * 8 bytes of R_X86_64_64 pointers to leaves)
          (for [pi (iterator.range 0 p.ptrs)]
            (let
              [peer : i64 (% (+ obj-tag pi) p.num-objs)]
              [sym : i64
                (if (and (not is-archive) (= peer obj-k))
                  (+ leaf-sym-base (% pi p.leaves))
                  (+
                    first-global
                    (intern-undef-sym!
                      (&mut globals)
                      (&mut umap)
                      (obj-leaf-name peer (% pi p.leaves))
                      stt-func)))]
              (relas.push-ref!
                (&mut roptrs-relas)
                (RelaEntry roptrs-buf.len sym r-x86-64-64 0))
              (le.push-u64! (&mut roptrs-buf) 0)))
          ;; Build .text.entry (entry dispatch function + _tl_start if is-root)
          ;; pushq %rbx; movq %rdi, %rbx
          (push-b! (&mut entry-buf) 0x53)
          (push-b! (&mut entry-buf) 0x48)
          (push-b! (&mut entry-buf) 0x89)
          (push-b! (&mut entry-buf) 0xfb)
          ;; Root .rodata.ptrs via PC32 load into scratch %rcx (not mixed into %rbx!)
          (push-b! (&mut entry-buf) 0x48)
          (push-b! (&mut entry-buf) 0x8b)
          (push-b! (&mut entry-buf) 0x0d)
          (relas.push-ref!
            (&mut entry-relas)
            (RelaEntry entry-buf.len sym-sec-roptrs r-x86-64-pc32 -4))
          (le.push-u32! (&mut entry-buf) 0)
          ;; Call all p.workers workers in order
          (for [w (iterator.range 0 p.workers)]
            (let
              [wsym : i64
                (if (< w local-workers-count)
                  (+ local-worker-base w)
                  (+ global-worker-base (- w local-workers-count)))]
              (emit-call-acc! (&mut entry-buf) (&mut entry-relas) wsym)))
          ;; Call 1 COMDAT function
          (let
            [csym : i64
              (if (> g-count 0)
                (array-ref comdat-fn-syms.slots 0)
                (+
                  first-global
                  (intern-undef-sym!
                    (&mut globals)
                    (&mut umap)
                    (comdat-fn-name (% (- obj-tag 1) p.num-comdat-groups))
                    stt-func)))]
            (emit-call-acc! (&mut entry-buf) (&mut entry-relas) csym))
          ;; Archive demand edges
          (let
            [live-m : i64 (live-members-per-archive p)]
            (if (not is-archive)
              (when
                (> p.num-archives 0)
                (for [m (iterator.range 0 live-m)]
                  (let
                    [is-head : bool (or (= (% m 4) 3) (= m (- live-m 1)))]
                    [chain-id : i64 (/ m 4)]
                    (when
                      (and is-head (= (% chain-id p.num-objs) obj-k))
                      (let
                        [asym : i64
                          (+
                            first-global
                            (intern-undef-sym!
                              (&mut globals)
                              (&mut umap)
                              (ar-entry-name 0 m)
                              stt-func))]
                        (emit-call-acc!
                          (&mut entry-buf)
                          (&mut entry-relas)
                          asym))))))
              (when
                (< mem-idx live-m)
                (when
                  (> (% mem-idx 4) 0)
                  (let
                    [prev-sym : i64
                      (+
                        first-global
                        (intern-undef-sym!
                          (&mut globals)
                          (&mut umap)
                          (ar-entry-name ar-idx (- mem-idx 1))
                          stt-func))]
                    (emit-call-acc!
                      (&mut entry-buf)
                      (&mut entry-relas)
                      prev-sym)))
                (when
                  (< (+ ar-idx 1) p.num-archives)
                  (let
                    [next-ar-sym : i64
                      (+
                        first-global
                        (intern-undef-sym!
                          (&mut globals)
                          (&mut umap)
                          (ar-entry-name (+ ar-idx 1) mem-idx)
                          stt-func))]
                    (emit-call-acc!
                      (&mut entry-buf)
                      (&mut entry-relas)
                      next-ar-sym))))))
          ;; movq %rbx, %rax; popq %rbx; ret
          (push-b! (&mut entry-buf) 0x48)
          (push-b! (&mut entry-buf) 0x89)
          (push-b! (&mut entry-buf) 0xd8)
          (push-b! (&mut entry-buf) 0x5b)
          (push-b! (&mut entry-buf) 0xc3)
          ;; Update entry symbol size
          (set! (array-ref globals.slots entry-gidx).size entry-buf.len)
          ;; If is-root (obj_0000.o), pad to 16-byte boundary and emit _tl_start!
          (when
            is-root
            (let
              [pad : i64 (- (align-up entry-buf.len 16) entry-buf.len)]
              (when (> pad 0) (push-nops! (&mut entry-buf) pad)))
            (let
              [start-off : i64 entry-buf.len]
              [all-entries : i64vec.Vec (i64vec.new)]
              (i64vec.push-ref! (&mut all-entries) entry-sym)
              (for [k (iterator.range 1 p.num-objs)]
                (i64vec.push-ref!
                  (&mut all-entries)
                  (+
                    first-global
                    (intern-undef-sym!
                      (&mut globals)
                      (&mut umap)
                      (obj-entry-name k)
                      stt-func))))
              (let
                [sym-abort-start : i64
                  (+
                    first-global
                    (intern-undef-sym!
                      (&mut globals)
                      (&mut umap)
                      "__start_tl_abort_sites"
                      stt-notype))]
                [sym-abort-stop : i64
                  (+
                    first-global
                    (intern-undef-sym!
                      (&mut globals)
                      (&mut umap)
                      "__stop_tl_abort_sites"
                      stt-notype))]
                [start-gidx : i64 globals.len]
                (symvec.push-ref!
                  (&mut globals)
                  (SymRec
                    "_tl_start"
                    stb-global
                    stt-func
                    0
                    sec-entry
                    start-off
                    0))
                (names.insert-ref! (&mut umap) "_tl_start" start-gidx)
                (emit-tl-start!
                  (&mut entry-buf)
                  (&mut entry-relas)
                  (& all-entries)
                  sym-abort-start
                  sym-abort-stop
                  sym-hex-local
                  sym-sec-bss
                  (* (expected-abort-sites p) 16))
                (set!
                  (array-ref globals.slots start-gidx).size
                  (- entry-buf.len start-off)))))
          ;; Build tl_abort_sites (16 bytes: R_X86_64_64 -> entry-sym, u64 obj-tag)
          (relas.push-ref!
            (&mut abort-relas)
            (RelaEntry 0 entry-sym r-x86-64-64 0))
          (le.push-u64! (&mut abort-buf) 0)
          (le.push-u64! (&mut abort-buf) obj-tag)
          ;; Push core sections in exact index order (sec-entry .. sec-tbss)
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".text.entry"
              sht-progbits
              (bit-or shf-alloc shf-execinstr)
              0
              0
              16
              0
              0
              entry-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              "tl_abort_sites"
              sht-progbits
              (bit-or shf-alloc shf-link-order)
              sec-entry
              0
              8
              0
              0
              abort-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".text.workers"
              sht-progbits
              (bit-or shf-alloc shf-execinstr)
              0
              0
              16
              0
              0
              workers-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".text.leaves"
              sht-progbits
              (bit-or shf-alloc shf-execinstr)
              0
              0
              16
              0
              0
              leaves-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".text.dead"
              sht-progbits
              (bit-or shf-alloc shf-execinstr)
              0
              0
              16
              0
              0
              dead-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec ".rodata" sht-progbits shf-alloc 0 0 8 0 0 ro-buf false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rodata.ptrs"
              sht-progbits
              shf-alloc
              0
              0
              8
              0
              0
              roptrs-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".data"
              sht-progbits
              (bit-or shf-alloc shf-write)
              0
              0
              8
              0
              0
              data-buf
              false))
          (secvec.push-ref!
            (&mut secs)
            (make-sec
              ".bss"
              sht-nobits
              (bit-or shf-alloc shf-write)
              0
              0
              8
              0
              64
              0
              false))
          (when
            defines-tls
            (secvec.push-ref!
              (&mut secs)
              (make-sec
                ".tbss"
                sht-nobits
                (bit-or (bit-or shf-alloc shf-write) shf-tls)
                0
                0
                8
                0
                8
                0
                false)))
          ;; Non-executable stack note
          (secvec.push-ref!
            (&mut secs)
            (make-sec ".note.GNU-stack" sht-progbits 0 0 0 1 0 0 0 false))
          ;; Push core RELA sections
          (+=
            total-relocs
            (+
              entry-relas.len
              (+
                abort-relas.len
                (+
                  workers-relas.len
                  (+ leaves-relas.len (+ dead-relas.len roptrs-relas.len))))))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rela.text.entry"
              sht-rela
              shf-info-link
              -1
              sec-entry
              8
              24
              0
              (encode-rela-bytes (& entry-relas))
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rela.tl_abort_sites"
              sht-rela
              shf-info-link
              -1
              sec-abort
              8
              24
              0
              (encode-rela-bytes (& abort-relas))
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rela.text.workers"
              sht-rela
              shf-info-link
              -1
              sec-workers
              8
              24
              0
              (encode-rela-bytes (& workers-relas))
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rela.text.leaves"
              sht-rela
              shf-info-link
              -1
              sec-leaves
              8
              24
              0
              (encode-rela-bytes (& leaves-relas))
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rela.text.dead"
              sht-rela
              shf-info-link
              -1
              sec-dead
              8
              24
              0
              (encode-rela-bytes (& dead-relas))
              false))
          (secvec.push-ref!
            (&mut secs)
            (SectionRec
              ".rela.rodata.ptrs"
              sht-rela
              shf-info-link
              -1
              sec-roptrs
              8
              24
              0
              (encode-rela-bytes (& roptrs-relas))
              false))
          ;; Optionally emit DWARF v4 sections + .rela.debug_*
          (when
            p.emit-dwarf
            (let
              [d-base : i64 secs.len]
              [d-relocs : i64 0]
              ;; Patch reserved local section symbols for .debug_abbrev, .debug_str, .debug_line, .debug_ranges
              (set! (array-ref locals.slots sym-dwarf-base).shndx d-base)
              (set!
                (array-ref locals.slots (+ sym-dwarf-base 1)).shndx
                (+ d-base 1))
              (set!
                (array-ref locals.slots (+ sym-dwarf-base 2)).shndx
                (+ d-base 3))
              (set!
                (array-ref locals.slots (+ sym-dwarf-base 3)).shndx
                (+ d-base 4))
              ;; Append DWARF sections using the already-reserved local symbols
              (let
                [abbrev : buf.ByteBufBuilder
                  (buf.byte-buf-builder-with-capacity 64)]
                [dstr : buf.ByteBufBuilder
                  (buf.byte-buf-builder-with-capacity 16384)]
                [info : buf.ByteBufBuilder
                  (buf.byte-buf-builder-with-capacity 32768)]
                [line : buf.ByteBufBuilder
                  (buf.byte-buf-builder-with-capacity 14336)]
                [ranges : buf.ByteBufBuilder
                  (buf.byte-buf-builder-with-capacity 4200)]
                [r-info : relas.Vec (relas.new)]
                [r-line : relas.Vec (relas.new)]
                [r-ranges : relas.Vec (relas.new)]
                [sym-abbrev : i64 sym-dwarf-base]
                [sym-str : i64 (+ sym-dwarf-base 1)]
                [sym-line : i64 (+ sym-dwarf-base 2)]
                [sym-ranges : i64 (+ sym-dwarf-base 3)]
                [num-strs : i64 512]
                [num-dies : i64 1200]
                [workers-size : i64 (* p.workers 128)]
                ;; 1. .debug_abbrev
                (push-b! (&mut abbrev) 1)
                (push-b! (&mut abbrev) 0x11)
                (push-b! (&mut abbrev) 1)
                (push-b! (&mut abbrev) 0x03)
                (push-b! (&mut abbrev) 0x0e)
                (push-b! (&mut abbrev) 0x11)
                (push-b! (&mut abbrev) 0x01)
                (push-b! (&mut abbrev) 0x12)
                (push-b! (&mut abbrev) 0x06)
                (push-b! (&mut abbrev) 0x10)
                (push-b! (&mut abbrev) 0x17)
                (push-b! (&mut abbrev) 0x55)
                (push-b! (&mut abbrev) 0x17)
                (push-b! (&mut abbrev) 0)
                (push-b! (&mut abbrev) 0)
                (push-b! (&mut abbrev) 2)
                (push-b! (&mut abbrev) 0x2e)
                (push-b! (&mut abbrev) 0)
                (push-b! (&mut abbrev) 0x03)
                (push-b! (&mut abbrev) 0x0e)
                (push-b! (&mut abbrev) 0x11)
                (push-b! (&mut abbrev) 0x01)
                (push-b! (&mut abbrev) 0x12)
                (push-b! (&mut abbrev) 0x06)
                (push-b! (&mut abbrev) 0x3a)
                (push-b! (&mut abbrev) 0x06)
                (push-b! (&mut abbrev) 0x3b)
                (push-b! (&mut abbrev) 0x06)
                (push-b! (&mut abbrev) 0)
                (push-b! (&mut abbrev) 0)
                (push-b! (&mut abbrev) 0)
                ;; 2. .debug_str (512 * 32 = 16384 bytes)
                (for [si (iterator.range 0 num-strs)]
                  (let
                    [tag : i64
                      (if (< si 256)
                        0
                        obj-tag)]
                    [h : String (hex-u64 (ro-word tag si))]
                    (buf.byte-buf-builder-append-string
                      (&mut dstr)
                      "tl_dwarf_sym_k_")
                    (push-str! (&mut dstr) (& h))
                    (push-b! (&mut dstr) 0)))
                ;; 3. .debug_info
                (let
                  [cu-len : i64 (+ 33 (* num-dies 25))]
                  (le.push-u32! (&mut info) cu-len)
                  (le.push-u16! (&mut info) 4)
                  (relas.push-ref!
                    (&mut r-info)
                    (RelaEntry info.len sym-abbrev r-x86-64-32 0))
                  (le.push-u32! (&mut info) 0)
                  (push-b! (&mut info) 8)
                  (push-b! (&mut info) 1)
                  (relas.push-ref!
                    (&mut r-info)
                    (RelaEntry info.len sym-str r-x86-64-32 0))
                  (le.push-u32! (&mut info) 0)
                  (relas.push-ref!
                    (&mut r-info)
                    (RelaEntry info.len sym-sec-workers r-x86-64-64 0))
                  (le.push-u64! (&mut info) 0)
                  (le.push-u32! (&mut info) workers-size)
                  (relas.push-ref!
                    (&mut r-info)
                    (RelaEntry info.len sym-line r-x86-64-32 0))
                  (le.push-u32! (&mut info) 0)
                  (relas.push-ref!
                    (&mut r-info)
                    (RelaEntry info.len sym-ranges r-x86-64-32 0))
                  (le.push-u32! (&mut info) 0)
                  (for [d (iterator.range 0 num-dies)]
                    (let
                      [str-off : i64 (* (% d num-strs) 32)]
                      [w-off : i64 (* (% d p.workers) 128)]
                      (push-b! (&mut info) 2)
                      (if (= (% d 4) 0)
                        (begin
                          (relas.push-ref!
                            (&mut r-info)
                            (RelaEntry info.len sym-str r-x86-64-32 str-off))
                          (le.push-u32! (&mut info) 0))
                        (le.push-u32! (&mut info) str-off))
                      (if (= (% d 4) 0)
                        (begin
                          (relas.push-ref!
                            (&mut r-info)
                            (RelaEntry
                              info.len
                              sym-sec-workers
                              r-x86-64-64
                              w-off))
                          (le.push-u64! (&mut info) 0))
                        (le.push-u64! (&mut info) 0))
                      (le.push-u32! (&mut info) 128)
                      (le.push-u32! (&mut info) 1)
                      (le.push-u32! (&mut info) (+ d 1))))
                  (push-b! (&mut info) 0))
                ;; 4. .debug_line
                (let
                  [hdr-bytes : buf.ByteBufBuilder
                    (buf.byte-buf-builder-with-capacity 64)]
                  [prog-bytes : buf.ByteBufBuilder
                    (buf.byte-buf-builder-with-capacity 12288)]
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 251)
                  (push-b! (&mut hdr-bytes) 14)
                  (push-b! (&mut hdr-bytes) 13)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 1)
                  (push-b! (&mut hdr-bytes) 0)
                  (buf.byte-buf-builder-append-string
                    (&mut hdr-bytes)
                    "unit.tl")
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (push-b! (&mut hdr-bytes) 0)
                  (let
                    [prog-base : i64 (+ 10 hdr-bytes.len)]
                    (for [li (iterator.range 0 64)]
                      (let
                        [w-off : i64 (* (% li p.workers) 128)]
                        (push-b! (&mut prog-bytes) 0)
                        (push-b! (&mut prog-bytes) 9)
                        (push-b! (&mut prog-bytes) 2)
                        (relas.push-ref!
                          (&mut r-line)
                          (RelaEntry
                            (+ prog-base prog-bytes.len)
                            sym-sec-workers
                            r-x86-64-64
                            w-off))
                        (le.push-u64! (&mut prog-bytes) 0)
                        (for [_step (iterator.range 0 180)]
                          (push-b! (&mut prog-bytes) 0x21))))
                    (push-b! (&mut prog-bytes) 0)
                    (push-b! (&mut prog-bytes) 1)
                    (push-b! (&mut prog-bytes) 1)
                    (le.push-u32!
                      (&mut line)
                      (+ 6 (+ hdr-bytes.len prog-bytes.len)))
                    (le.push-u16! (&mut line) 4)
                    (le.push-u32! (&mut line) hdr-bytes.len)
                    (buf.byte-buf-builder-append-array-range
                      (&mut line)
                      (& hdr-bytes.slots)
                      0
                      hdr-bytes.len)
                    (buf.byte-buf-builder-append-array-range
                      (&mut line)
                      (& prog-bytes.slots)
                      0
                      prog-bytes.len)))
                ;; 5. .debug_ranges
                (for [ri (iterator.range 0 256)]
                  (let
                    [w-off : i64 (* (% ri p.workers) 128)]
                    (if (< ri 64)
                      (begin
                        (relas.push-ref!
                          (&mut r-ranges)
                          (RelaEntry
                            ranges.len
                            sym-sec-workers
                            r-x86-64-64
                            w-off))
                        (le.push-u64! (&mut ranges) 0)
                        (relas.push-ref!
                          (&mut r-ranges)
                          (RelaEntry
                            ranges.len
                            sym-sec-workers
                            r-x86-64-64
                            (+ w-off 128)))
                        (le.push-u64! (&mut ranges) 0))
                      (begin
                        (le.push-u64! (&mut ranges) w-off)
                        (le.push-u64! (&mut ranges) (+ w-off 128))))))
                (le.push-u64! (&mut ranges) 0)
                (le.push-u64! (&mut ranges) 0)
                ;; Push DWARF sections (indices d-base .. d-base+4) + 3 RELA sections
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec
                    ".debug_abbrev"
                    sht-progbits
                    0
                    0
                    0
                    1
                    0
                    0
                    abbrev
                    true))
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec
                    ".debug_str"
                    sht-progbits
                    shf-merge-strings
                    0
                    0
                    1
                    1
                    0
                    dstr
                    true))
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec ".debug_info" sht-progbits 0 0 0 1 0 0 info true))
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec ".debug_line" sht-progbits 0 0 0 1 0 0 line true))
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec
                    ".debug_ranges"
                    sht-progbits
                    0
                    0
                    0
                    8
                    0
                    0
                    ranges
                    true))
                (set! d-relocs (+ r-info.len (+ r-line.len r-ranges.len)))
                (+= dwarf-relocs d-relocs)
                (+= total-relocs d-relocs)
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec
                    ".rela.debug_info"
                    sht-rela
                    shf-info-link
                    -1
                    (+ d-base 2)
                    8
                    24
                    0
                    (encode-rela-bytes (& r-info))
                    true))
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec
                    ".rela.debug_line"
                    sht-rela
                    shf-info-link
                    -1
                    (+ d-base 3)
                    8
                    24
                    0
                    (encode-rela-bytes (& r-line))
                    true))
                (secvec.push-ref!
                  (&mut secs)
                  (SectionRec
                    ".rela.debug_ranges"
                    sht-rela
                    shf-info-link
                    -1
                    (+ d-base 4)
                    8
                    24
                    0
                    (encode-rela-bytes (& r-ranges))
                    true)))))
          (serialize-elf
            (&mut secs)
            (& locals)
            (& globals)
            (& group-sig-global-idxs)
            (& group-sec-idxs)
            total-relocs
            dwarf-relocs
            g-count))))))

;; GNU System V archive header helper (60 bytes)
(define (push-padded!
  [b : (&mut buf.ByteBufBuilder)]
  [text : (& str)]
  [width : i64]) : unit
  (let
    [n : i64 (string.string-length text)]
    (push-str! b text)
    (for [_i (iterator.range n width)]
      (push-b! b 32))))

(define (push-ar-header!
  [b : (&mut buf.ByteBufBuilder)]
  [name : (& str)]
  [mode : (& str)]
  [size : i64]) : unit
  (push-padded! b name 16)
  (push-padded! b "0" 12)
  (push-padded! b "0" 6)
  (push-padded! b "0" 6)
  (push-padded! b mode 8)
  (let
    [sz : String (string.int->string size)]
    (push-padded! b (& sz) 10))
  (push-b! b 96)
  (push-b! b 10))

(defstruct ArMemberRec
  (name String)
  (bytes (__tl_dyn-array u8))
  (exports strvec.Vec))

(import (vector.vector ArMemberRec core) as armems)

(define (write-archive!
  [p : (& Profile)]
  [ar-idx : i64]
  [out-path : (& str)]
  [stats : (&mut ObjStats)]) : bool
  (let
    [members : armems.Vec (armems.new)]
    [total-syms : i64 0]
    [sym-str-bytes : i64 0]
    [payload-total : i64 0]
    (for [m (iterator.range 0 p.members-per-ar)]
      (let
        [built : BuiltObj (build-unit p true 0 ar-idx m)]
        [mname : String (cat.str-cat (cat.str-cat "m" (pad4 m)) ".o/")]
        [blen : i64 (array-length built.bytes)]
        (+= stats.dwarf-bytes built.stats.dwarf-bytes)
        (+= stats.symbols built.stats.symbols)
        (+= stats.relocs built.stats.relocs)
        (+= stats.dwarf-relocs built.stats.dwarf-relocs)
        (+= stats.comdat-groups built.stats.comdat-groups)
        (+= payload-total (+ 60 (+ blen (% blen 2))))
        (for [ei (iterator.range 0 built.exports.len)]
          (+= total-syms 1)
          (+=
            sym-str-bytes
            (+ (string.string-length (& (array-ref built.exports.slots ei))) 1)))
        (armems.push-ref!
          (&mut members)
          (ArMemberRec mname built.bytes built.exports))))
    ;; Compute GNU '/' symbol index size & member file offsets
    (let
      [idx-size : i64 (+ 4 (+ (* total-syms 4) sym-str-bytes))]
      [idx-pad : i64 (% idx-size 2)]
      [first-member-off : i64 (+ 8 (+ 60 (+ idx-size idx-pad)))]
      [total-ar-size : i64 (+ first-member-off payload-total)]
      [member-offs : (__tl_dyn-array i64) (__tl_make-array i64 members.len)]
      [cursor : i64 first-member-off]
      [ar : buf.ByteBufBuilder
        (buf.byte-buf-builder-with-capacity total-ar-size)]
      (for [m (iterator.range 0 members.len)]
        (set! (array-ref member-offs m) cursor)
        (let
          [blen : i64 (array-length (array-ref members.slots m).bytes)]
          (+= cursor (+ 60 (+ blen (% blen 2))))))
      ;; Magic + '/' index member
      (buf.byte-buf-builder-append-string (&mut ar) "!<arch>\n")
      (push-ar-header! (&mut ar) "/" "0" idx-size)
      (push-be-u32! (&mut ar) total-syms)
      (for [m (iterator.range 0 members.len)]
        (let
          [off : i64 (array-ref member-offs m)]
          [ecount : i64 (array-ref members.slots m).exports.len]
          (for [_ei (iterator.range 0 ecount)]
            (push-be-u32! (&mut ar) off))))
      (for [m (iterator.range 0 members.len)]
        (let
          [ecount : i64 (array-ref members.slots m).exports.len]
          (for [ei (iterator.range 0 ecount)]
            (push-str!
              (&mut ar)
              (& (array-ref (array-ref members.slots m).exports.slots ei)))
            (push-b! (&mut ar) 0))))
      (when (= idx-pad 1) (push-b! (&mut ar) 10))
      ;; Member headers + payloads
      (for [m (iterator.range 0 members.len)]
        (let
          [blen : i64 (array-length (array-ref members.slots m).bytes)]
          (push-ar-header!
            (&mut ar)
            (& (array-ref members.slots m).name)
            "100644"
            blen)
          (buf.byte-buf-builder-append-array-range
            (&mut ar)
            (& (array-ref members.slots m).bytes)
            0
            blen)
          (when (= (% blen 2) 1) (push-b! (&mut ar) 10))))
      (+= stats.total-bytes ar.len)
      (let
        [out-buf : byte_buf.ByteBuf
          (byte_buf.from-array (buf.byte-buf-builder-finish-array (& ar)))]
        (match (io.try-write-file out-path (byte_buf.as-bytes (& out-buf)))
          [(OkIoUnit) true]
          [(ErrIoUnit e)
            (io.eprint "linker-bench-gen: {}\n" (io.error-message e))
            false])))))

;; Exact software evaluator matching the emitted freestanding x86-64 program
(define (eval-unit
  [p : (& Profile)]
  [is-archive : bool]
  [obj-k : i64]
  [ar-idx : i64]
  [mem-idx : i64]
  [acc-in : u64]
  [tls-state : (&mut (__tl_dyn-array u64))]) : u64
  (let
    [obj-tag : i64
      (if is-archive
        (+ (+ p.num-objs 1) (+ (* ar-idx p.members-per-ar) mem-idx))
        (+ obj-k 1))]
    [num-tls : i64 (tls-slot-count p)]
    [tls-slot-id : i64 (% (- obj-tag 1) num-tls)]
    [ro-words : i64 (/ p.rodata-bytes 8)]
    [data-words : i64 (/ p.data-bytes 8)]
    [g-count : i64
      (if is-archive
        (/ p.comdat-per-obj 2)
        p.comdat-per-obj)]
    [acc : u64 acc-in]
    ;; Workers
    (for [w (iterator.range 0 p.workers)]
      (let
        [wi1 : i64 (+ 2 (% (+ (* w 3) 0) (- ro-words 2)))]
        [wi2 : i64 (+ 2 (% (+ (* w 3) 1) (- ro-words 2)))]
        [wi3 : i64 (+ 2 (% (+ (* w 3) 2) (- ro-words 2)))]
        [di4 : i64 (% (+ (* w 2) 0) data-words)]
        [di5 : i64 (% (+ (* w 2) 1) data-words)]
        [peer1 : i64 (% (+ obj-tag w) p.num-objs)]
        [peer2 : i64 (% (+ obj-tag (+ w 1)) p.num-objs)]
        [peer3 : i64 (% (+ obj-tag (+ w 2)) p.num-objs)]
        [leaf0-wi : i64 (+ 2 (% (% w p.leaves) (- ro-words 2)))]
        [leaf1-wi : i64 (+ 2 (% (% w p.leaves) (- ro-words 2)))]
        [leaf2-wi : i64 (+ 2 (% (% (+ w 1) p.leaves) (- ro-words 2)))]
        [leaf3-wi : i64 (+ 2 (% (% (+ w 2) p.leaves) (- ro-words 2)))]
        [comdat-gid : i64
          (if (> g-count 0)
            (% (+ (- obj-tag 1) (% w g-count)) p.num-comdat-groups)
            (% (+ obj-tag w) p.num-comdat-groups))]
        (set! acc (bit-xor acc (ro-word obj-tag wi1)))
        (set! acc (+ acc (ro-word obj-tag wi2)))
        (set! acc (bit-xor acc (ro-word obj-tag wi3)))
        (set! acc (+ acc (data-word obj-tag di4)))
        (set! acc (bit-xor acc (data-word obj-tag di5)))
        ;; TLS update & xor
        (let
          [tv : u64 (+ (array-ref tls-state tls-slot-id) acc)]
          (set! (array-ref tls-state tls-slot-id) tv)
          (set! acc (bit-xor acc tv)))
        ;; 5 calls: c0 (local leaf), c1..c3 (direct peer leaves), c4 (COMDAT)
        (set! acc (eval-leaf acc (ro-word obj-tag leaf0-wi)))
        (set! acc (eval-leaf acc (ro-word (+ peer1 1) leaf1-wi)))
        (set! acc (eval-leaf acc (ro-word (+ peer2 1) leaf2-wi)))
        (set! acc (eval-leaf acc (ro-word (+ peer3 1) leaf3-wi)))
        (set! acc (eval-comdat acc (comdat-word comdat-gid)))))
    ;; Entry COMDAT call
    (set!
      acc
      (eval-comdat acc (comdat-word (% (- obj-tag 1) p.num-comdat-groups))))
    ;; Archive chain calls
    (let
      [live-m : i64 (live-members-per-archive p)]
      (if (not is-archive)
        (when
          (> p.num-archives 0)
          (for [m (iterator.range 0 live-m)]
            (let
              [is-head : bool (or (= (% m 4) 3) (= m (- live-m 1)))]
              [chain-id : i64 (/ m 4)]
              (when
                (and is-head (= (% chain-id p.num-objs) obj-k))
                (set! acc (eval-unit p true 0 0 m acc tls-state))))))
        (when
          (< mem-idx live-m)
          (when
            (> (% mem-idx 4) 0)
            (set! acc (eval-unit p true 0 ar-idx (- mem-idx 1) acc tls-state)))
          (when
            (< (+ ar-idx 1) p.num-archives)
            (set! acc (eval-unit p true 0 (+ ar-idx 1) mem-idx acc tls-state))))))
    acc))

(define (compute-expected-checksum [p : (& Profile)]) : u64
  (let
    [tls-state : (__tl_dyn-array u64) (__tl_make-array u64 (tls-slot-count p))]
    [acc : u64 (cast 1311768467463790320 : u64)]
    (for [k (iterator.range 0 p.num-objs)]
      (set! acc (eval-unit p false k 0 0 acc (&mut tls-state))))
    (bit-xor acc (cast (* (expected-abort-sites p) 16) : u64))))

(define (write-text-file [path : (& str)] [text : (& str)]) : bool
  (match (io.try-write-file path (byte_buf.str-as-bytes text))
    [(OkIoUnit) true]
    [(ErrIoUnit e)
      (io.eprint "linker-bench-gen: {}\n" (io.error-message e))
      false]))

(define (format-pct1 [part : i64] [total : i64]) : String
  (if (<= total 0)
    "0.0"
    (let
      [tenths : i64 (/ (* part 1000) total)]
      [whole : i64 (/ tenths 10)]
      [frac : i64 (% tenths 10)]
      (cat.str-cat
        (cat.str-cat (string.int->string whole) ".")
        (string.int->string frac)))))

(define (generate-profile [p : (& Profile)] [out-dir : (& str)]) : i64
  (let
    [mk : i64 (fs.mkdir-status out-dir)]
    [_ignored : i64 mk]
    [rsp : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 8192)]
    [stats : ObjStats (ObjStats 0 0 0 0 0 0)]
    ;; Direct .o objects
    (for [k (iterator.range 0 p.num-objs)]
      (let
        [rel : String (cat.str-cat (cat.str-cat "obj_" (pad4 k)) ".o")]
        [path : String
          (cat.str-cat (cat.str-cat (string.copy out-dir) "/") rel)]
        [built : BuiltObj (build-unit p false k 0 0)]
        [out-buf : byte_buf.ByteBuf (byte_buf.from-array built.bytes)]
        (+= stats.total-bytes built.stats.total-bytes)
        (+= stats.dwarf-bytes built.stats.dwarf-bytes)
        (+= stats.symbols built.stats.symbols)
        (+= stats.relocs built.stats.relocs)
        (+= stats.dwarf-relocs built.stats.dwarf-relocs)
        (+= stats.comdat-groups built.stats.comdat-groups)
        (match (io.try-write-file (& path) (byte_buf.as-bytes (& out-buf)))
          [(OkIoUnit) unit]
          [(ErrIoUnit e)
            (io.eprint "linker-bench-gen: {}\n" (io.error-message e))
            (return 1)])
        (push-str! (&mut rsp) (& path))
        (push-b! (&mut rsp) 10)))
    ;; Indexed GNU .a archives
    (for [a (iterator.range 0 p.num-archives)]
      (let
        [rel : String
          (cat.str-cat (cat.str-cat "lib_" (string.int->string a)) ".a")]
        [path : String
          (cat.str-cat (cat.str-cat (string.copy out-dir) "/") rel)]
        (unless (write-archive! p a (& path) (&mut stats)) (return 1))
        (push-str! (&mut rsp) (& path))
        (push-b! (&mut rsp) 10)))
    ;; Write inputs.rsp, expected.stdout, expected.exit, workload-stats.tsv
    (let
      [rsp-path : String (cat.str-cat (string.copy out-dir) "/inputs.rsp")]
      [rsp-text : String (buf.byte-buf-builder-finish-string (& rsp))]
      [stdout-path : String
        (cat.str-cat (string.copy out-dir) "/expected.stdout")]
      [expected-hex : String (hex-u64 (compute-expected-checksum p))]
      [stdout-text : String (cat.str-cat (cat.str-cat "ok " expected-hex) "\n")]
      [exit-path : String (cat.str-cat (string.copy out-dir) "/expected.exit")]
      [stats-path : String
        (cat.str-cat (string.copy out-dir) "/workload-stats.tsv")]
      [st : buf.ByteBufBuilder (buf.byte-buf-builder-with-capacity 512)]
      (unless (write-text-file (& rsp-path) (& rsp-text)) (return 1))
      (unless (write-text-file (& stdout-path) (& stdout-text)) (return 1))
      (unless (write-text-file (& exit-path) "42\n") (return 1))
      (buf.byte-buf-builder-append-string
        (&mut st)
        "profile\tobjects\tarchives\tarchive_members\tlive_archive_members\ttotal_input_bytes\tdwarf_bytes\tdwarf_pct\tsymbols\trelocs\tdwarf_relocs\tcomdat_groups\ttls_vars\tabort_sites\n")
      (push-str! (&mut st) (& p.name))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string p.num-objs))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string p.num-archives))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string (* p.num-archives p.members-per-ar)))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string (* p.num-archives (live-members-per-archive p))))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string stats.total-bytes))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string stats.dwarf-bytes))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (format-pct1 stats.dwarf-bytes stats.total-bytes))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string stats.symbols))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string stats.relocs))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string stats.dwarf-relocs))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string stats.comdat-groups))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string (tls-slot-count p)))
      (push-b! (&mut st) 9)
      (buf.byte-buf-builder-append-string
        (&mut st)
        (string.int->string (expected-abort-sites p)))
      (push-b! (&mut st) 10)
      (let
        [st-text : String (buf.byte-buf-builder-finish-string (& st))]
        (unless (write-text-file (& stats-path) (& st-text)) (return 1)))
      0)))

(define (main) : i64
  (unless
    (= (io.arg-count) 3)
    (io.eprint
      "usage: gen <smoke|release_medium|release_large|debug_large> <out-dir>\n")
    (return 2))
  (let
    [profile-name : String (io.arg 1)]
    [out-dir : String (io.arg 2)]
    (match (make-profile (& profile-name))
      [(ErrProfile reason)
        (io.eprint "linker-bench-gen: {}\n" reason)
        2]
      [(OkProfile p) (generate-profile (& p) (& out-dir))])))