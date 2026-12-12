;; compiler_abi.tl - Shared x86_64 ABI facts for backend and regalloc.
;;
;; This file is intentionally pass-dependency-free: regalloc and backend both
;; import it, so it must not depend on either pass. Helpers expose ABI facts by
;; index/count; pass-specific list types and allocation policy stay in callers.
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(defenum CompilerRegTargetAbi
  (Linux)
  (Windows))

;; Calling convention is independent of the target. Backend-owned boundaries
;; keep the platform contract; calls between TypeLisp bodies use Internal.
(defenum CompilerCallConvention
  (Internal)
  (Platform))

;; Canonical physical-register codes shared by regalloc and the backend.
;;
;; GP codes deliberately match the x86 low register encoding.  XMM and the
;; width-neutral allocator vector spelling occupy two compact arithmetic
;; ranges: they are distinct logical homes (so output keeps its class), while
;; `compiler-abi-register-ownership-id` folds both ranges onto the same XMM
;; family for physical interference.  Mask registers occupy a third range.
;;
;; Strings are accepted only by `compiler-abi-register-id-from-spelling`, the
;; ingress boundary for legacy, test and spelling-carrying emission helpers,
;; and produced only by `compiler-abi-register-spelling`, the
;; emission/diagnostic boundary.
(define compiler-reg-id-invalid : i64
  -1)
(define compiler-reg-id-rax : i64
  0)
(define compiler-reg-id-rcx : i64
  1)
(define compiler-reg-id-rdx : i64
  2)
(define compiler-reg-id-rbx : i64
  3)
(define compiler-reg-id-rsp : i64
  4)
(define compiler-reg-id-rbp : i64
  5)
(define compiler-reg-id-rsi : i64
  6)
(define compiler-reg-id-rdi : i64
  7)
(define compiler-reg-id-r8 : i64
  8)
(define compiler-reg-id-r9 : i64
  9)
(define compiler-reg-id-r10 : i64
  10)
(define compiler-reg-id-r11 : i64
  11)
(define compiler-reg-id-r12 : i64
  12)
(define compiler-reg-id-r13 : i64
  13)
(define compiler-reg-id-r14 : i64
  14)
(define compiler-reg-id-r15 : i64
  15)
(define compiler-reg-id-xmm-base : i64
  32)
(define compiler-reg-id-vec-base : i64
  64)
(define compiler-reg-id-mask-base : i64
  96)
(define compiler-reg-id-family-count : i64
  32)
(define compiler-reg-id-mask-count : i64
  8)

(define (compiler-abi-xmm-register-id [index : i64]) : i64
  (if (and (>= index 0) (< index compiler-reg-id-family-count))
    (+ compiler-reg-id-xmm-base index)
    compiler-reg-id-invalid))

(define (compiler-abi-vector-register-id [index : i64]) : i64
  (if (and (>= index 0) (< index compiler-reg-id-family-count))
    (+ compiler-reg-id-vec-base index)
    compiler-reg-id-invalid))

(define (compiler-abi-mask-register-id [index : i64]) : i64
  (if (and (>= index 0) (< index compiler-reg-id-mask-count))
    (+ compiler-reg-id-mask-base index)
    compiler-reg-id-invalid))

(define (compiler-abi-xmm-register-id? [reg-id : i64]) : bool
  (and
    (>= reg-id compiler-reg-id-xmm-base)
    (< reg-id (+ compiler-reg-id-xmm-base compiler-reg-id-family-count))))

(define (compiler-abi-vector-register-id? [reg-id : i64]) : bool
  (and
    (>= reg-id compiler-reg-id-vec-base)
    (< reg-id (+ compiler-reg-id-vec-base compiler-reg-id-family-count))))

(define (compiler-abi-mask-register-id? [reg-id : i64]) : bool
  (and
    (>= reg-id compiler-reg-id-mask-base)
    (< reg-id (+ compiler-reg-id-mask-base compiler-reg-id-mask-count))))

(define (compiler-abi-register-vector-family-index [reg-id : i64]) : i64
  (if (compiler-abi-xmm-register-id? reg-id)
    (- reg-id compiler-reg-id-xmm-base)
    (if (compiler-abi-vector-register-id? reg-id)
      (- reg-id compiler-reg-id-vec-base)
      -1)))

(define (compiler-abi-register-ownership-id [reg-id : i64]) : i64
  (let
    [family : i64 (compiler-abi-register-vector-family-index reg-id)]
    (if (>= family 0)
      (+ compiler-reg-id-xmm-base family)
      reg-id)))

(define (compiler-abi-registers-overlap? [left : i64] [right : i64]) : bool
  (=
    (compiler-abi-register-ownership-id left)
    (compiler-abi-register-ownership-id right)))

(define (compiler-abi-register-with-vector-class [reg-id : i64] [vector : bool]) : i64
  (let
    [family : i64 (compiler-abi-register-vector-family-index reg-id)]
    (if (< family 0)
      compiler-reg-id-invalid
      (if vector
        (compiler-abi-vector-register-id family)
        (compiler-abi-xmm-register-id family)))))

(define (compiler-abi-register-decimal-suffix
  [text : (& str)]
  [start : i64]
  [max : i64]) : i64
  (let
    [n : i64 (string.string-length text)]
    [i : i64 start]
    [value : i64 0]
    [valid : bool
      (and
        (< start n)
        (not (and (> n (+ start 1)) (= (string.string-ref text start) '0'))))]
    (while (and valid (< i n))
      (let
        [digit : i64 (cast (string.string-ref text i) : i64)]
        (if (and (>= digit 48) (<= digit 57))
          (begin
            (set! value (+ (* value 10) (- digit 48)))
            (+= i 1))
          (set! valid false))))
    (if (and valid (<= value max))
      value
      -1)))

;; The general-purpose register `spelling` names (`%rax`..`%r15`), read from
;; at most its first four characters; `compiler-reg-id-invalid` otherwise.
(define (compiler-abi-gp-register-id-from-spelling
  [spelling : (& spelling str)]) : i64
  (let
    [n : i64 (string.string-length spelling)]
    (if (or
      (< n 3)
      (> n 4)
      (not (= (string.string-ref spelling 0) '%'))
      (not (= (string.string-ref spelling 1) 'r')))
      compiler-reg-id-invalid
      (let
        [c2 : char (string.string-ref spelling 2)]
        (cond
          [(= n 3)
            (cond
              [(= c2 '8') compiler-reg-id-r8]
              [(= c2 '9') compiler-reg-id-r9]
              [else compiler-reg-id-invalid])]
          [(= c2 '1')
            (let
              [digit : i64 (- (cast (string.string-ref spelling 3) : i64) 48)]
              (if (and (>= digit 0) (<= digit 5))
                (+ compiler-reg-id-r10 digit)
                compiler-reg-id-invalid))]
          [else
            (let
              [c3 : char (string.string-ref spelling 3)]
              (cond
                [(and (= c2 'a') (= c3 'x')) compiler-reg-id-rax]
                [(and (= c2 'c') (= c3 'x')) compiler-reg-id-rcx]
                [(and (= c2 'd') (= c3 'x')) compiler-reg-id-rdx]
                [(and (= c2 'b') (= c3 'x')) compiler-reg-id-rbx]
                [(and (= c2 's') (= c3 'p')) compiler-reg-id-rsp]
                [(and (= c2 'b') (= c3 'p')) compiler-reg-id-rbp]
                [(and (= c2 's') (= c3 'i')) compiler-reg-id-rsi]
                [(and (= c2 'd') (= c3 'i')) compiler-reg-id-rdi]
                [else compiler-reg-id-invalid]))])))))

(define (compiler-abi-register-id-from-spelling [spelling : (& str)]) : i64
  (let
    [gp : i64 (compiler-abi-gp-register-id-from-spelling spelling)]
    (cond
      [(>= gp 0) gp]
      [else
        (let
          [n : i64 (string.string-length spelling)]
          [is-xmm : bool
            (and
              (> n 4)
              (= (string.string-ref spelling 0) '%')
              (= (string.string-ref spelling 1) 'x')
              (= (string.string-ref spelling 2) 'm')
              (= (string.string-ref spelling 3) 'm'))]
          [is-vec : bool
            (and
              (> n 4)
              (= (string.string-ref spelling 0) '%')
              (or
                (and
                  (= (string.string-ref spelling 1) 'v')
                  (= (string.string-ref spelling 2) 'e')
                  (= (string.string-ref spelling 3) 'c'))
                (and
                  (or
                    (= (string.string-ref spelling 1) 'y')
                    (= (string.string-ref spelling 1) 'z'))
                  (= (string.string-ref spelling 2) 'm')
                  (= (string.string-ref spelling 3) 'm'))))]
          [is-mask : bool
            (and
              (> n 2)
              (= (string.string-ref spelling 0) '%')
              (= (string.string-ref spelling 1) 'k'))]
          (cond
            [is-xmm
              (compiler-abi-xmm-register-id
                (compiler-abi-register-decimal-suffix spelling 4 31))]
            [is-vec
              (compiler-abi-vector-register-id
                (compiler-abi-register-decimal-suffix spelling 4 31))]
            [is-mask
              (compiler-abi-mask-register-id
                (compiler-abi-register-decimal-suffix spelling 2 7))]
            [else compiler-reg-id-invalid]))])))

(define (compiler-abi-register-spelling [reg-id : i64]) : String
  (cond
    [(= reg-id compiler-reg-id-rax) "%rax"]
    [(= reg-id compiler-reg-id-rcx) "%rcx"]
    [(= reg-id compiler-reg-id-rdx) "%rdx"]
    [(= reg-id compiler-reg-id-rbx) "%rbx"]
    [(= reg-id compiler-reg-id-rsp) "%rsp"]
    [(= reg-id compiler-reg-id-rbp) "%rbp"]
    [(= reg-id compiler-reg-id-rsi) "%rsi"]
    [(= reg-id compiler-reg-id-rdi) "%rdi"]
    [(= reg-id compiler-reg-id-r8) "%r8"]
    [(= reg-id compiler-reg-id-r9) "%r9"]
    [(= reg-id compiler-reg-id-r10) "%r10"]
    [(= reg-id compiler-reg-id-r11) "%r11"]
    [(= reg-id compiler-reg-id-r12) "%r12"]
    [(= reg-id compiler-reg-id-r13) "%r13"]
    [(= reg-id compiler-reg-id-r14) "%r14"]
    [(= reg-id compiler-reg-id-r15) "%r15"]
    [(compiler-abi-xmm-register-id? reg-id)
      (str_cat.str-cat
        "%xmm"
        (string.int->string (- reg-id compiler-reg-id-xmm-base)))]
    [(compiler-abi-vector-register-id? reg-id)
      (str_cat.str-cat
        "%vec"
        (string.int->string (- reg-id compiler-reg-id-vec-base)))]
    [(compiler-abi-mask-register-id? reg-id)
      (str_cat.str-cat
        "%k"
        (string.int->string (- reg-id compiler-reg-id-mask-base)))]
    [else ""]))

(define (compiler-abi-linux? [abi : CompilerRegTargetAbi]) : bool
  (match abi
    [(Linux) true]
    [(Windows) false]))

(define (compiler-abi-windows? [abi : CompilerRegTargetAbi]) : bool
  (match abi
    [(Linux) false]
    [(Windows) true]))

(define (compiler-abi-internal? [convention : CompilerCallConvention]) : bool
  (match convention
    [(Internal) true]
    [(Platform) false]))

;; The integer registers an Internal-convention function can home values in,
;; on every target ABI: the whole GP file (%rax..%r15) except %rsp, the stack,
;; and %rbp, the frame pointer whenever a frame is kept. Both ABIs' Internal
;; caller- and callee-saved GP pools partition exactly these 14 (9 + 5), so
;; this is a target-independent cost fact: the optimizer prices register
;; pressure against it and its output stays target-identical.
(define (compiler-abi-internal-gp-register-pool-count) : i64
  (- (+ (- compiler-reg-id-r15 compiler-reg-id-rax) 1) 2))

;; C export identifiers exclude '$'; the private body cannot collide with its
;; public C entry. Package consumers resolve the same Internal identity.
(define (compiler-abi-c-export-body-symbol [symbol : String]) : String
  (str_cat.str-cat symbol "$typelisp"))

(define (compiler-abi-c-export-body-symbol? [symbol : (& str)]) : bool
  (let
    [len : i64 (string.string-length symbol)]
    (and (> len 9) (string.is-string-prefix-at symbol "$typelisp" (- len 9)))))

(define (compiler-abi-internal-link-symbol
  [abi : CompilerRegTargetAbi]
  [symbol : String]) : String
  ;; Package metadata keeps the target-independent body identity. SysV shares
  ;; its C/Internal convention and resolves that reserved identity to the C
  ;; symbol; Win64 needs the distinct Internal body and Platform bridge.
  (if (and
    (not (compiler-abi-platform-entry-bridge? abi))
    (compiler-abi-c-export-body-symbol? (& symbol)))
    (string.substring symbol 0 (- (string.string-length (& symbol)) 9))
    symbol))

(define (compiler-abi-platform-entry-bridge? [abi : CompilerRegTargetAbi]) : bool
  (match abi
    [(Linux) false]
    [(Windows) true]))

;; Windows Internal arguments use six positional slots. Platform boundaries
;; retain Win64's four slots and its nonvolatile RSI/RDI contract.
(define (compiler-abi-gp-arg-register-count
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 6]
    [(Windows)
      (if (compiler-abi-internal? convention)
        6
        4)]))

(define (compiler-abi-float-arg-register-count
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 8]
    [(Windows)
      (if (compiler-abi-internal? convention)
        6
        4)]))

(define (compiler-abi-arg-banks-independent?
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]) : bool
  (match abi
    [(Linux) true]
    [(Windows) false]))

(define (compiler-abi-gp-arg-register-id
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [idx : i64]) : i64
  (match abi
    [(Linux)
      (cond
        [(= idx 0) compiler-reg-id-rdi]
        [(= idx 1) compiler-reg-id-rsi]
        [(= idx 2) compiler-reg-id-rdx]
        [(= idx 3) compiler-reg-id-rcx]
        [(= idx 4) compiler-reg-id-r8]
        [(= idx 5) compiler-reg-id-r9]
        [else compiler-reg-id-invalid])]
    [(Windows)
      (cond
        [(= idx 0) compiler-reg-id-rcx]
        [(= idx 1) compiler-reg-id-rdx]
        [(= idx 2) compiler-reg-id-r8]
        [(= idx 3) compiler-reg-id-r9]
        [(not (compiler-abi-internal? convention)) compiler-reg-id-invalid]
        [(= idx 4) compiler-reg-id-rsi]
        [(= idx 5) compiler-reg-id-rdi]
        [else compiler-reg-id-invalid])]))

(define (compiler-abi-gp-arg-register
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [idx : i64]) : String
  (compiler-abi-register-spelling
    (compiler-abi-gp-arg-register-id abi convention idx)))

(define (compiler-abi-float-arg-register-id
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [idx : i64]) : i64
  (match abi
    [(Linux)
      (if (and (>= idx 0) (< idx 8))
        (compiler-abi-xmm-register-id idx)
        compiler-reg-id-invalid)]
    [(Windows)
      (if (and
        (>= idx 0)
        (< idx (compiler-abi-float-arg-register-count abi convention)))
        (compiler-abi-xmm-register-id idx)
        compiler-reg-id-invalid)]))

(define (compiler-abi-float-arg-register
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [idx : i64]) : String
  (compiler-abi-register-spelling
    (compiler-abi-float-arg-register-id abi convention idx)))

(define (compiler-abi-outgoing-shadow-space
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 0]
    [(Windows)
      (if (compiler-abi-internal? convention)
        0
        32)]))

;; System V classifies a by-value aggregate into eightbytes: it travels in
;; registers when its classes fit and is copied onto the stack otherwise. Win64
;; passes any aggregate wider than eight bytes by reference instead.
(define (compiler-abi-aggregate-eightbyte-classes?
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]) : bool
  (match abi
    [(Linux) true]
    [(Windows) false]))

;; System V variadic calls report the number of vector registers they use in
;; `%al`. Win64 instead duplicates each floating variadic argument into its
;; integer register.
(define (compiler-abi-varargs-vector-count-in-al?
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]) : bool
  (match abi
    [(Linux) true]
    [(Windows) false]))

(define (compiler-abi-caller-saved-gp-register?
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [reg-id : i64]) : bool
  (or
    (= reg-id compiler-reg-id-rax)
    (= reg-id compiler-reg-id-rcx)
    (= reg-id compiler-reg-id-rdx)
    (= reg-id compiler-reg-id-r8)
    (= reg-id compiler-reg-id-r9)
    (= reg-id compiler-reg-id-r10)
    (= reg-id compiler-reg-id-r11)
    (and
      (or (= reg-id compiler-reg-id-rsi) (= reg-id compiler-reg-id-rdi))
      (or (not (compiler-abi-windows? abi)) (compiler-abi-internal? convention)))))

(define (compiler-abi-stack-call-arg-for-banks?
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [is-float : bool]
  [int-idx : i64]
  [float-idx : i64]
  [position : i64]) : bool
  (if (compiler-abi-arg-banks-independent? abi convention)
    (if is-float
      (>= float-idx (compiler-abi-float-arg-register-count abi convention))
      (>= int-idx (compiler-abi-gp-arg-register-count abi convention)))
    (>= position (compiler-abi-gp-arg-register-count abi convention))))

(define (compiler-abi-caller-saved-gp-register-count
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 9]
    [(Windows)
      (if (compiler-abi-internal? convention)
        9
        7)]))

(define (compiler-abi-caller-saved-gp-register-id
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [idx : i64]) : i64
  (match abi
    [(Linux)
      (cond
        [(= idx 0) compiler-reg-id-rax]
        [(= idx 1) compiler-reg-id-rcx]
        [(= idx 2) compiler-reg-id-rdx]
        [(= idx 3) compiler-reg-id-rsi]
        [(= idx 4) compiler-reg-id-rdi]
        [(= idx 5) compiler-reg-id-r8]
        [(= idx 6) compiler-reg-id-r9]
        [(= idx 7) compiler-reg-id-r10]
        [(= idx 8) compiler-reg-id-r11]
        [else compiler-reg-id-invalid])]
    [(Windows)
      (cond
        [(= idx 0) compiler-reg-id-r9]
        [(= idx 1) compiler-reg-id-rcx]
        [(= idx 2) compiler-reg-id-rdx]
        [(= idx 3) compiler-reg-id-rax]
        [(= idx 4) compiler-reg-id-r8]
        [(= idx 5) compiler-reg-id-r10]
        [(= idx 6) compiler-reg-id-r11]
        [(not (compiler-abi-internal? convention)) compiler-reg-id-invalid]
        [(= idx 7) compiler-reg-id-rsi]
        [(= idx 8) compiler-reg-id-rdi]
        [else compiler-reg-id-invalid])]))

(define (compiler-abi-callee-saved-gp-register-count
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 5]
    [(Windows)
      (if (compiler-abi-internal? convention)
        5
        7)]))

(define (compiler-abi-callee-saved-gp-register-id
  [abi : CompilerRegTargetAbi]
  [convention : CompilerCallConvention]
  [idx : i64]) : i64
  (if (and
    (compiler-abi-windows? abi)
    (not (compiler-abi-internal? convention)))
    (cond
      [(= idx 0) compiler-reg-id-rbx]
      [(= idx 1) compiler-reg-id-rsi]
      [(= idx 2) compiler-reg-id-rdi]
      [(= idx 3) compiler-reg-id-r12]
      [(= idx 4) compiler-reg-id-r13]
      [(= idx 5) compiler-reg-id-r14]
      [(= idx 6) compiler-reg-id-r15]
      [else compiler-reg-id-invalid])
    (cond
      [(= idx 0) compiler-reg-id-rbx]
      [(= idx 1) compiler-reg-id-r12]
      [(= idx 2) compiler-reg-id-r13]
      [(= idx 3) compiler-reg-id-r14]
      [(= idx 4) compiler-reg-id-r15]
      [else compiler-reg-id-invalid])))

(define (compiler-abi-caller-saved-xmm-register-count
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 16]
    [(Windows) 6]))

(define (compiler-abi-caller-saved-xmm-register-id
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]
  [idx : i64]) : i64
  (if (< idx 0)
    compiler-reg-id-invalid
    (match abi
      [(Linux)
        (if (< idx 16)
          (compiler-abi-xmm-register-id idx)
          compiler-reg-id-invalid)]
      [(Windows)
        (if (< idx 6)
          (compiler-abi-xmm-register-id idx)
          compiler-reg-id-invalid)])))

(define (compiler-abi-callee-saved-xmm-register-count
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]) : i64
  (match abi
    [(Linux) 0]
    [(Windows) 10]))

(define (compiler-abi-callee-saved-xmm-register-id
  [abi : CompilerRegTargetAbi]
  [_convention : CompilerCallConvention]
  [idx : i64]) : i64
  (match abi
    [(Linux) compiler-reg-id-invalid]
    [(Windows)
      (if (and (>= idx 0) (< idx 10))
        (compiler-abi-xmm-register-id (+ idx 6))
        compiler-reg-id-invalid)]))