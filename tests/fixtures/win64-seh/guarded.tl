;; Direct Win64 build. The verifier distinguishes the located bounds check
;; (length two) from the two unlocated checks (length three) after linking.
(import stdlib.io)
(import stdlib.string)
(import stdlib.iterator)

(define (add [x : i64])
  (:cold) : i64
  (if (= x 0)
    3
    (+ x (add (- x 1)))))

(define (idx0 [a : (& (Array i64 2))] [i : i64])
  (:cold) : i64
  (let
    [n (add i)]
    (+ (array-ref (deref a) i) n)))

;; Macro-generated bounds checks have no source location and call the
;; Platform abort handler directly, requiring 32 bytes of home space.
(defmacro (checked) : Decls
  `(begin
    (define (idx [a : (& (Array i64 3))] [i : i64])
      (:cold) : i64
      (+ (array-ref (deref a) i) 1))
    (define (caller [a : (& (Array i64 3))] [i : i64])
      (:cold) : i64
      (let
        [n (add i)]
        (+ (array-ref (deref a) i) n)))))

(checked)

;; Keep the direct build on the closed PE path. Importing the two ntdll
;; functions directly would require an SDK link.
(unsafe
  (extern (load-library [name : (Ptr u8)]) : i64 (:symbol "LoadLibraryA")))

(unsafe
  (extern (find-lookup [dll : i64] [name : (Ptr u8)]) : (CFunc
    unsafe-nullable
    (-> i64 i64 i64 i64)) (:symbol "GetProcAddress")))

(unsafe
  (extern (find-unwind [dll : i64] [name : (Ptr u8)]) : (CFunc
    unsafe-nullable
    (-> i32 i64 i64 i64 i64 i64 i64 i64 i64)) (:symbol "GetProcAddress")))

(unsafe
  (extern (allocate [address : i64] [size : i64] [kind : i32] [protect : i32]) : i64 (:symbol "VirtualAlloc")))

(define (number [i : i64]) : i64
  (match (string.parse-i64 (& (io.arg i)))
    [(OkParseI64 n) n]
    [_ (io.panic "invalid unwind argument")]))

(define (read-word [address : i64]) : i64
  (unsafe
    (ptr-read (int->ptr (cast address : u64) : (Ptr i64)))))

(define (store-word [address : i64] [word : i64]) : unit
  (unsafe
    (ptr-write! (int->ptr (cast address : u64) : (MutPtr i64)) word)))

;; A located return PC is stored as a signed delta from its own word.
(extern rows-begin (:symbol "tl_abort_rows_begin") : i32)
(extern rows-end (:symbol "tl_abort_rows_end") : i32)

(define (located? [pc : i64]) : bool
  (unsafe
    (let
      [row (cast (ptr->int (ptr-addr-of rows-begin)) : i64)]
      [end (cast (ptr->int (ptr-addr-of rows-end)) : i64)]
      (while (< row end)
        (let
          [delta (ptr-read (int->ptr (cast row : u64) : (Ptr i32)))]
          (when (= (+ row (cast delta : i64)) pc) (return true)))
        (+= row 4))
      false)))

;; Recreate the stack at one linked return PC from the disassembled path,
;; independently of .pdata. Each push saves its own Windows register number.
(define (probe) : i64
  (unsafe
    (let
      [dll (load-library (io.array-const-ptr (io.c-string "ntdll.dll")))]
      [lookup
        (c-fn-check
          (find-lookup
            dll
            (io.array-const-ptr (io.c-string "RtlLookupFunctionEntry"))))]
      [unwind
        (c-fn-check
          (find-unwind
            dll
            (io.array-const-ptr (io.c-string "RtlVirtualUnwind"))))]
      [pc (number 1)]
      [depth (number 2)]
      [context (allocate 0 8192 0x3000 4)]
      [scratch (+ context 2048)]
      [sp (+ context 4096)]
      [entry-sp (+ sp depth)]
      (unless
        (and
          (!= context 0)
          (>= depth 8)
          (< depth 4096)
          (= (located? pc) (= (number 3) 1)))
        (return 1))
      ;; CONTEXT.Rsp, CONTEXT.Rip and the caller's return address.
      (store-word (+ context 0x98) sp)
      (store-word (+ context 0xf8) pc)
      (store-word entry-sp 0x5eed)
      (for [i (iterator.range 4 (io.arg-count))]
        (store-word (- entry-sp (* 8 (- i 3))) (number i)))
      (let
        [entry (lookup pc scratch 0)]
        (when (= entry 0) (return 2))
        (unwind
          0
          (read-word scratch)
          pc
          entry
          context
          (+ scratch 8)
          (+ scratch 16)
          0))
      (unless
        (and
          (= (read-word (+ context 0x98)) (+ entry-sp 8))
          (= (read-word (+ context 0xf8)) 0x5eed))
        (return 3))
      ;; The general registers in CONTEXT start at Rax (offset 0x78).
      (for [i (iterator.range 4 (io.arg-count))]
        (let
          [reg (number i)]
          (unless (= (read-word (+ context 0x78 (* 8 reg))) reg) (return 4))))
      0)))

(define (main) : i64
  (when (> (io.arg-count) 2) (return (probe)))
  (let
    [a : (Array i64 2) (array 7 11)]
    [b : (Array i64 3) (array 7 11 13)]
    [i (- (io.arg-count) 1)]
    (+ (idx0 (& a) i) (idx (& b) i) (caller (& b) i))))