;; AMD64 short import object payloads and the import name policy the COFF
;; import reader shares. Named modes encode the public symbol in the short
;; record; the import name follows the selected transformation.
(import stdlib.clone)
(import stdlib.byte_buf_core as bytes)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

;; kind: code=0, data=1, const=2. name-mode: ordinal=0, exact=1,
;; no-prefix=2, undecorate=3. Ordinal mode requires hint=0 and import-name="";
;; named modes require ordinal=0. EXPORTAS=4 is deliberately unsupported.
(defstruct CoffImportPlan
  (public-name String)
  (import-name String)
  (ordinal i64)
  (hint i64)
  (kind i64)
  (name-mode i64))

(clone.gen-clone CoffImportPlan)

;; Names stay below COFF's u32 layout maximum.
(define coff-import-max-name : i64
  4096)

(defmacro (coff-import-len [s : Expr]) : Expr
  `(__tl_string_length ,s))

(defmacro (coff-import-char [s : Expr] [i : Expr]) : Expr
  `(__tl_string_ref ,s ,i))

(define (coff-import-valid-name? [s : (& s str)] [allow-dot : bool]) : bool
  (let
    [n : i64 (coff-import-len s)]
    [i : i64 0]
    [ok : bool (and (> n 0) (<= n coff-import-max-name))]
    (while (and ok (< i n))
      (let
        [c : i64 (cast (coff-import-char s i) : i64)]
        (if (or
          (< c 33)
          (> c 126)
          (= c 47)
          (= c 92)
          (and (not allow-dot) (= c 46)))
          (set! ok false)
          unit)
        (+= i 1)))
    ok))

(define (coff-import-valid-dll-part? [s : (& s str)]) : bool
  (and
    (coff-import-valid-name? s true)
    (not (= (coff-import-char s 0) '.'))
    (not (= (coff-import-char s (- (coff-import-len s) 1)) '.'))
    (not (string.contains-char s ':'))
    (not (string.contains-char s '*'))
    (not (string.contains-char s '?'))
    (not (string.contains-char s '"'))
    (not (string.contains-char s '<'))
    (not (string.contains-char s '>'))
    (not (string.contains-char s '|'))))

(define (coff-import-push8! [b : (&mut b bytes.ByteBufBuilder)] [v : i64]) : unit
  (bytes.byte-buf-builder-push b (cast (bit-and v 255) : u8)))

(define (coff-import-push16! [b : (&mut b bytes.ByteBufBuilder)] [v : i64]) : unit
  (coff-import-push8! b v)
  (coff-import-push8! b (shr v 8)))

(define (coff-import-push32! [b : (&mut b bytes.ByteBufBuilder)] [v : i64]) : unit
  (coff-import-push16! b v)
  (coff-import-push16! b (shr v 16)))

(define (coff-import-text! [b : (&mut b bytes.ByteBufBuilder)] [s : String]) : unit
  (bytes.byte-buf-builder-append-string b s))

(define (coff-import-cstr! [b : (&mut b bytes.ByteBufBuilder)] [s : String]) : unit
  (coff-import-text! b s)
  (coff-import-push8! b 0))

(define (coff-import-short [dll : String] [plan : CoffImportPlan]) : String
  (let
    [b : bytes.ByteBufBuilder
      (bytes.byte-buf-builder-with-capacity
        (+ 22 (coff-import-len plan.public-name) (coff-import-len dll)))]
    (coff-import-push16! (&mut b) 0)
    (coff-import-push16! (&mut b) 0xffff)
    (coff-import-push16! (&mut b) 0)
    (coff-import-push16! (&mut b) 0x8664)
    (coff-import-push32! (&mut b) 0)
    (coff-import-push32!
      (&mut b)
      (+ 2 (coff-import-len plan.public-name) (coff-import-len dll)))
    (coff-import-push16!
      (&mut b)
      (if (= plan.name-mode 0)
        plan.ordinal
        plan.hint))
    (coff-import-push16! (&mut b) (bit-or plan.kind (shl plan.name-mode 2)))
    (coff-import-cstr! (&mut b) (string.copy (& plan.public-name)))
    (coff-import-cstr! (&mut b) dll)
    (bytes.byte-buf-builder-to-string (& b))))

(define (coff-import-effective-name [public-name : String] [mode : i64]) : String
  (if (or (= mode 0) (= mode 1))
    public-name
    (let
      [n : i64 (coff-import-len public-name)]
      [first : char (coff-import-char public-name 0)]
      [start : i64
        (if (or (= first '?') (= first '@') (= first '_'))
          1
          0)]
      [at : i64 (string.index-of-byte public-name 1 (cast '@' : u8))]
      (if (= mode 3)
        (string.substring
          public-name
          start
          (-
            (if (>= at 0)
              at
              n)
            start))
        (string.substring public-name start (- n start))))))

(define (coff-import-symbol [plan : CoffImportPlan] [which : i64]) : String
  (if (= which 0)
    (string.copy (& plan.public-name))
    (cat.str-cat "__imp_" (string.copy (& plan.public-name)))))