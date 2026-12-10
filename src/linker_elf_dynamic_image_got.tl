;; x86-64 GOT access relaxation and dynamic relocation order for the dynamic
;; image writer (#8294, #8295).
;;
;; psABI §Relocation: an R_X86_64_GOTPCRELX or R_X86_64_REX_GOTPCRELX access
;; may become a direct one when its symbol binds locally, is not absolute in
;; position-independent output and lies within ±2 GiB. The binding plan proves
;; the first two (`bind.form-direct`/`bind.form-copy` on the edge); every image
;; address is below `layout.max-image`, under 2 GiB, which proves the third.
;; This module proves the instruction: only these exact encodings relax.
;;
;;   mov  foo@GOTPCREL(%rip), %reg  8b /r (mod 00, rm 101) -> lea  8d /r
;;   call *foo@GOTPCREL(%rip)       ff 15                  -> addr32 call  67 e8
;;   jmp  *foo@GOTPCREL(%rip)       ff 25                  -> jmp foo; nop e9 .. 90
;;
;; `test` and `binop` forms rewrite to a sign-extended 32-bit absolute
;; immediate, which an ET_DYN image cannot hold without a text relocation, so
;; they keep the GOT load, as does any other encoding, an addend other than
;; -4, and a field too close to its section's start to carry the opcode.
(import linker_static_graph as graph)
(import linker_elf_dynamic_bind as bind)
(import stdlib.byte_le as le)
(import stdlib.vector)
(import (vector.vector i64) as keys)
(import stdlib.sort)
(import (sort.vec i64) as key_sort)

(define r-gotpcrelx : i64
  41)
(define r-rex-gotpcrelx : i64
  42)
(define r-relative : i64
  8)

;; Relaxation forms.
(define relax-none : i64
  0)
(define relax-mov : i64
  1)
(define relax-call : i64
  2)
(define relax-jmp : i64
  3)

(define (byte-at [bytes : (& b (__tl_dyn-array u8))] [at : i64]) : i64
  (cast (array-ref bytes at) : i64))

;; The relaxation an R_X86_64_GOTPCRELX (41) or R_X86_64_REX_GOTPCRELX (42)
;; field at `offset` of `bytes` admits, or `relax-none`.
(define (relax-form
  [bytes : (& b (__tl_dyn-array u8))]
  [offset : i64]
  [kind : i64]
  [addend : i64]) : i64
  (let
    [lead : i64
      (if (= kind r-rex-gotpcrelx)
        3
        2)]
    (unless
      (and
        (or (= kind r-gotpcrelx) (= kind r-rex-gotpcrelx))
        (= addend -4)
        (>= offset lead)
        (<= (+ offset 4) (array-length bytes)))
      (return relax-none))
    (let
      [op : i64 (byte-at bytes (- offset 2))]
      [modrm : i64 (byte-at bytes (- offset 1))]
      (cond
        [(and
            (= kind r-rex-gotpcrelx)
            (!= (bit-and (byte-at bytes (- offset 3)) 240) 64))
          relax-none]
        [(and (= op 139) (= (bit-and modrm 199) 5)) relax-mov]
        [(= kind r-rex-gotpcrelx) relax-none]
        [(and (= op 255) (= modrm 21)) relax-call]
        [(and (= op 255) (= modrm 37)) relax-jmp]
        [else relax-none]))))

;; Rewrite the relaxable instruction whose field is at image address `place`
;; (addresses equal file offsets) to reach `target + addend` directly. False
;; when the displacement does not fit 32 bits; `out` is then unchanged.
(define (relax!
  [out : (&mut (__tl_dyn-array u8))]
  [place : i64]
  [form : i64]
  [target : i64]
  [addend : i64]) : bool
  (let
    [field : i64
      (if (= form relax-jmp)
        (- place 1)
        place)]
    [value : i64 (- (+ target addend) field)]
    (when (or (< value -2147483648) (> value 2147483647)) (return false))
    (cond
      [(= form relax-mov) (set! (array-ref out (- place 2)) (cast 141 : u8))]
      [(= form relax-call)
        (set! (array-ref out (- place 2)) (cast 103 : u8))
        (set! (array-ref out (- place 1)) (cast 232 : u8))]
      [else
        (set! (array-ref out (- place 2)) (cast 233 : u8))
        (set! (array-ref out (+ place 3)) (cast 144 : u8))])
    (le.set-u32! out field (bit-and value 4294967295))
    true))

;; .rela.dyn order: R_X86_64_RELATIVE rows first by offset, so DT_RELACOUNT
;; covers them; every other row keeps its emission order. Row `index` gets a
;; key whose ascending order is that order: an offset is below
;; `layout.max-image` (2^28) and an index below 2^32, so a RELATIVE key is
;; below 2^60 and every other key above it.
(define (order-key [kind : i64] [offset : i64] [index : i64]) : i64
  (if (= kind r-relative)
    (bit-or (shl offset 32) index)
    (bit-or (shl 1 61) index)))

(define (order-index [key : i64]) : i64
  (bit-and key 4294967295))

(define (order! [rows : (&mut keys.Vec)]) : unit
  (key_sort.sort! rows))

;; The relaxation of edge `e` of `section`: an instruction form above when
;; the binding plan bound the edge's symbol locally, else `relax-none` and the
;; access keeps its GOT slot.
(define (edge-relaxation
  [g : (& r graph.Graph)]
  [p : (& bind.Plan)]
  [section : (& graph.LinkSection)]
  [e : i64]) : i64
  (let
    [edge : (& r graph.LinkEdge) (& (array-ref g.edges.slots e))]
    [form : i64 (bind.edge-form p e)]
    (if (or (= form bind.form-direct) (= form bind.form-copy))
      (relax-form (& section.bytes) edge.offset edge.kind edge.addend)
      relax-none)))