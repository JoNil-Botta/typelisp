;; compiler_float.tl - Compiler-facing wrappers for deterministic float helpers.
(import stdlib.format)
(import stdlib.io)
(import stdlib.math)
(import stdlib.option)
(import (option.option i64) as option_i64)
(import compiler_ast_types as ast)

(defenum CompilerFloatMaybeF64
  (CompilerFloatNoF64)
  (CompilerFloatSomeF64 f64))

(defenum CompilerFloatMaybeBits
  (CompilerFloatNoBits)
  (CompilerFloatSomeBits u64))

(defenum CompilerFiniteCastInput
  (CompilerFiniteCastNoInput)
  (CompilerFiniteCastInputI64 i64)
  (CompilerFiniteCastInputChar char)
  (CompilerFiniteCastInputF64 f64)
  (CompilerFiniteCastInputF32 f64))

(defenum CompilerFiniteCastResult
  (CompilerFiniteCastNoResult)
  (CompilerFiniteCastResultI64 i64)
  (CompilerFiniteCastResultChar char)
  (CompilerFiniteCastResultF64 f64)
  (CompilerFiniteCastResultF32 f64))

(define (compiler-float-decimal-syntax? [text : String]) : bool
  (match (io.float-parse-decimal text)
    [(IoFloatSomeDecimal _ _ _) true]
    [(IoFloatNoDecimal) false]))

(define (compiler-float-parse-f64 [text : String]) : CompilerFloatMaybeF64
  (match (io.float-parse-f64 text)
    [(IoFloatSomeF64 value) (CompilerFloatSomeF64 value)]
    [(IoFloatNoF64) (CompilerFloatNoF64)]))

(define (compiler-float-f64-from-bits [bits : u64]) : f64
  (io.float-f64-from-bits bits))

(define (compiler-float-f64-bits [value : f64]) : u64
  (io.float-f64-bits value))

(define (compiler-float-f32-from-bits [bits : u32]) : f32
  (io.float-f32-from-bits bits))

(define (compiler-float-f32-bits [value : f32]) : u32
  (io.float-f32-bits value))

(define (compiler-float-f32-bits-from-f64 [value : f64]) : u32
  (compiler-float-f32-bits (cast value : f32)))

(define (compiler-float-f32-bits-to-f64 [bits : u64]) : f64
  (cast (compiler-float-f32-from-bits (cast bits : u32)) : f64))

(define (compiler-float-f64-finite? [value : f64]) : bool
  (io.float-f64-finite? value))

(define (compiler-float-round-f32-as-f64 [value : f64]) : f64
  (io.float-round-f32-as-f64 value))

(define (compiler-float-f64-mul-add-bits
  [a-bits : u64]
  [b-bits : u64]
  [c-bits : u64]) : u64
  (math.math-fma-bits a-bits b-bits c-bits 53 11))

(define (compiler-float-f32-mul-add-bits
  [a-bits : u32]
  [b-bits : u32]
  [c-bits : u32]) : u32
  (cast
    (math.math-fma-bits
      (cast a-bits : u64)
      (cast b-bits : u64)
      (cast c-bits : u64)
      24
      8)
    : u32))

(define (compiler-float-f64-mul-add [a : f64] [b : f64] [c : f64]) : f64
  (compiler-float-f64-from-bits
    (compiler-float-f64-mul-add-bits
      (compiler-float-f64-bits a)
      (compiler-float-f64-bits b)
      (compiler-float-f64-bits c))))

(define (compiler-float-f32-mul-add-as-f64 [a : f64] [b : f64] [c : f64]) : f64
  (compiler-float-f32-bits-to-f64
    (cast
      (compiler-float-f32-mul-add-bits
        (compiler-float-f32-bits-from-f64 a)
        (compiler-float-f32-bits-from-f64 b)
        (compiler-float-f32-bits-from-f64 c))
      : u64)))

(define (compiler-finite-cast-integer-type? [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (I64) (I32) (I16) (I8) (U64) (U32) (U16) (U8)) true]
    [_ false]))

(define (compiler-finite-cast-int-or-char-type? [ty : (& ast.AstType)]) : bool
  (if (compiler-finite-cast-integer-type? ty)
    true
    (match ty
      [(Char) true]
      [_ false])))

(define (compiler-finite-cast-float-type? [ty : (& ast.AstType)]) : bool
  (match ty
    [(or (F64) (F32)) true]
    [_ false]))

(define (compiler-finite-cast-normalize-i64
  [value : i64]
  [ty : (& ast.AstType)]) : i64
  (match ty
    [(I64) (cast (cast value : i64) : i64)]
    [(I32) (cast (cast value : i32) : i64)]
    [(I16) (cast (cast value : i16) : i64)]
    [(I8) (cast (cast value : i8) : i64)]
    [(U64) (cast (cast value : u64) : i64)]
    [(U32) (cast (cast value : u32) : i64)]
    [(U16) (cast (cast value : u16) : i64)]
    [(U8) (cast (cast value : u8) : i64)]
    [(Char) (cast (cast value : char) : i64)]
    [_ value]))

(define (compiler-finite-cast-input-to-i64
  [input : CompilerFiniteCastInput]
  [from-ty : (& ast.AstType)]) : option_i64.Option
  (if (compiler-finite-cast-int-or-char-type? from-ty)
    (match input
      [(CompilerFiniteCastInputI64 value)
        (Some (compiler-finite-cast-normalize-i64 value from-ty))]
      [(CompilerFiniteCastInputChar value)
        (Some (compiler-finite-cast-normalize-i64 (cast value : i64) from-ty))]
      [_ (None)])
    (None)))

(define (compiler-finite-cast-input-to-f64
  [input : CompilerFiniteCastInput]
  [from-ty : (& ast.AstType)]) : CompilerFloatMaybeF64
  (match from-ty
    [(F64)
      (match input
        [(CompilerFiniteCastInputF64 value)
          (if (compiler-float-f64-finite? value)
            (CompilerFloatSomeF64 value)
            (CompilerFloatNoF64))]
        [_ (CompilerFloatNoF64)])]
    [(F32)
      (match input
        [(CompilerFiniteCastInputF32 value)
          (let
            [rounded : f64 (compiler-float-round-f32-as-f64 value)]
            (if (compiler-float-f64-finite? rounded)
              (CompilerFloatSomeF64 rounded)
              (CompilerFloatNoF64)))]
        [_ (CompilerFloatNoF64)])]
    [_ (CompilerFloatNoF64)]))

(define (compiler-finite-cast-int-to-f64
  [value : i64]
  [from-ty : (& ast.AstType)]) : f64
  (match from-ty
    [(U64) (cast (cast value : u64) : f64)]
    [(U32) (cast (cast value : u32) : f64)]
    [(U16) (cast (cast value : u16) : f64)]
    [(U8) (cast (cast value : u8) : f64)]
    [(Char) (cast (cast value : char) : f64)]
    [_ (cast value : f64)]))

;; Convert directly to binary32 before widening the exact result for compiler
;; storage. Going through binary64 first double-rounds U64 values whose low
;; bits distinguish the two sides of a binary32 midpoint above 2^63.
(define (compiler-finite-cast-int-to-f32-as-f64
  [value : i64]
  [from-ty : (& ast.AstType)]) : f64
  (match from-ty
    [(U64) (cast (cast (cast value : u64) : f32) : f64)]
    [(U32) (cast (cast (cast value : u32) : f32) : f64)]
    [(U16) (cast (cast (cast value : u16) : f32) : f64)]
    [(U8) (cast (cast (cast value : u8) : f32) : f64)]
    [(Char) (cast (cast (cast value : char) : f32) : f64)]
    [_ (cast (cast value : f32) : f64)]))

(define (compiler-finite-cast-int-to-float-result
  [value : i64]
  [from-ty : (& ast.AstType)]
  [to-ty : (& ast.AstType)]) : CompilerFiniteCastResult
  (match to-ty
    [(F64)
      (let
        [as-f64 : f64 (compiler-finite-cast-int-to-f64 value from-ty)]
        (if (compiler-float-f64-finite? as-f64)
          (CompilerFiniteCastResultF64 as-f64)
          (CompilerFiniteCastNoResult)))]
    [(F32)
      (let
        [rounded : f64 (compiler-finite-cast-int-to-f32-as-f64 value from-ty)]
        (if (compiler-float-f64-finite? rounded)
          (CompilerFiniteCastResultF32 rounded)
          (CompilerFiniteCastNoResult)))]
    [_ (CompilerFiniteCastNoResult)]))

(define (compiler-finite-cast-u64-f32-bits-eq? [value : u64] [want : u32]) : bool
  (match (compiler-finite-cast-fold
    (CompilerFiniteCastInputI64 (cast value : i64))
    (U64)
    (F32))
    [(CompilerFiniteCastResultF32 rounded)
      (= (compiler-float-f32-bits (cast rounded : f32)) want)]
    [_ false]))

(define (compiler-finite-cast-float-in-target-range?
  [value : f64]
  [to-ty : (& ast.AstType)]) : bool
  (if (not (compiler-float-f64-finite? value))
    false
    (match to-ty
      [(I64)
        (and (>= value -9223372036854775808.0) (< value 9223372036854775808.0))]
      [(I32) (and (>= value -2147483648.0) (< value 2147483648.0))]
      [(I16) (and (>= value -32768.0) (< value 32768.0))]
      [(I8) (and (>= value -128.0) (< value 128.0))]
      [(U64) (and (>= value 0.0) (< value 18446744073709551616.0))]
      [(U32) (and (>= value 0.0) (< value 4294967296.0))]
      [(U16) (and (>= value 0.0) (< value 65536.0))]
      [(or (U8) (Char)) (and (>= value 0.0) (< value 256.0))]
      [_ false])))

(define (compiler-finite-cast-float-to-int-result
  [value : f64]
  [to-ty : (& ast.AstType)]) : CompilerFiniteCastResult
  (if (not (compiler-finite-cast-float-in-target-range? value to-ty))
    (CompilerFiniteCastNoResult)
    (match to-ty
      [(I64) (CompilerFiniteCastResultI64 (cast (cast value : i64) : i64))]
      [(I32) (CompilerFiniteCastResultI64 (cast (cast value : i32) : i64))]
      [(I16) (CompilerFiniteCastResultI64 (cast (cast value : i16) : i64))]
      [(I8) (CompilerFiniteCastResultI64 (cast (cast value : i8) : i64))]
      [(U64)
        ;; Keep the host execution of the compiler inside signed conversion's
        ;; defined range too. The payload is stored as i64, so restoring bit 63
        ;; produces the exact u64 bits consumed by the optimizer/backend.
        (CompilerFiniteCastResultI64
          (if (< value 9223372036854775808.0)
            (cast value : i64)
            (bit-or
              (cast (- value 9223372036854775808.0) : i64)
              -9223372036854775808)))]
      [(U32) (CompilerFiniteCastResultI64 (cast (cast value : u32) : i64))]
      [(U16) (CompilerFiniteCastResultI64 (cast (cast value : u16) : i64))]
      [(U8) (CompilerFiniteCastResultI64 (cast (cast value : u8) : i64))]
      [(Char) (CompilerFiniteCastResultChar (cast (cast value : u8) : char))]
      [_ (CompilerFiniteCastNoResult)])))

(define (compiler-finite-cast-float-to-float-result
  [value : f64]
  [to-ty : (& ast.AstType)]) : CompilerFiniteCastResult
  (match to-ty
    [(F64)
      (if (compiler-float-f64-finite? value)
        (CompilerFiniteCastResultF64 value)
        (CompilerFiniteCastNoResult))]
    [(F32)
      (let
        [rounded : f64 (compiler-float-round-f32-as-f64 value)]
        (if (compiler-float-f64-finite? rounded)
          (CompilerFiniteCastResultF32 rounded)
          (CompilerFiniteCastNoResult)))]
    [_ (CompilerFiniteCastNoResult)]))

(define (compiler-finite-cast-int-to-int-result
  [value : i64]
  [to-ty : (& ast.AstType)]) : CompilerFiniteCastResult
  (match to-ty
    [(Char)
      (CompilerFiniteCastResultChar
        (cast (compiler-finite-cast-normalize-i64 value to-ty) : char))]
    [_
      (if (compiler-finite-cast-integer-type? to-ty)
        (CompilerFiniteCastResultI64
          (compiler-finite-cast-normalize-i64 value to-ty))
        (CompilerFiniteCastNoResult))]))

(define (compiler-finite-cast-fold
  [input : CompilerFiniteCastInput]
  [from-ty : ast.AstType]
  [to-ty : ast.AstType]) : CompilerFiniteCastResult
  (if (compiler-finite-cast-int-or-char-type? (& from-ty))
    (match (compiler-finite-cast-input-to-i64 input (& from-ty))
      [(Some n)
        (if (compiler-finite-cast-int-or-char-type? (& to-ty))
          (compiler-finite-cast-int-to-int-result n (& to-ty))
          (if (compiler-finite-cast-float-type? (& to-ty))
            (compiler-finite-cast-int-to-float-result n (& from-ty) (& to-ty))
            (CompilerFiniteCastNoResult)))]
      [(None) (CompilerFiniteCastNoResult)])
    (if (compiler-finite-cast-float-type? (& from-ty))
      (match (compiler-finite-cast-input-to-f64 input (& from-ty))
        [(CompilerFloatSomeF64 n)
          (if (compiler-finite-cast-int-or-char-type? (& to-ty))
            (compiler-finite-cast-float-to-int-result n (& to-ty))
            (if (compiler-finite-cast-float-type? (& to-ty))
              (compiler-finite-cast-float-to-float-result n (& to-ty))
              (CompilerFiniteCastNoResult)))]
        [(CompilerFloatNoF64) (CompilerFiniteCastNoResult)])
      (CompilerFiniteCastNoResult))))

(define (compiler-float-format-f64 [value : f64]) : String
  (format.format-float-core value))

(define (compiler-float-parse-f64-bits [text : String]) : CompilerFloatMaybeBits
  (match (compiler-float-parse-f64 text)
    [(CompilerFloatSomeF64 value)
      (if (compiler-float-f64-finite? value)
        (CompilerFloatSomeBits (compiler-float-f64-bits value))
        (CompilerFloatNoBits))]
    [(CompilerFloatNoF64) (CompilerFloatNoBits)]))

(define (compiler-float-parse-f32-bits [text : String]) : CompilerFloatMaybeBits
  (match (compiler-float-parse-f64 text)
    [(CompilerFloatSomeF64 value)
      (let
        [rounded : f64 (compiler-float-round-f32-as-f64 value)]
        (if (compiler-float-f64-finite? rounded)
          (CompilerFloatSomeBits
            (cast (compiler-float-f32-bits-from-f64 rounded) : u64))
          (CompilerFloatNoBits)))]
    [(CompilerFloatNoF64) (CompilerFloatNoBits)]))

(define (compiler-float-parse-bits-eq? [text : String] [want : u64]) : bool
  (match (compiler-float-parse-f64-bits text)
    [(CompilerFloatSomeBits bits) (= bits want)]
    [(CompilerFloatNoBits) false]))

(define (compiler-float-parse-f32-bits-eq? [text : String] [want : u64]) : bool
  (match (compiler-float-parse-f32-bits text)
    [(CompilerFloatSomeBits bits) (= bits want)]
    [(CompilerFloatNoBits) false]))

(define (compiler-float-self-test) : bool
  (and
    (compiler-float-parse-bits-eq? "0.1" 0x3fb999999999999a)
    (compiler-float-parse-bits-eq? "0.10000000000000001" 0x3fb999999999999a)
    (compiler-float-parse-bits-eq? "0.10000000000000002" 0x3fb999999999999b)
    (compiler-float-parse-bits-eq? "9007199254740993.0" 0x4340000000000000)
    (compiler-float-parse-bits-eq? "1e+17" 0x4376345785d8a000)
    (compiler-float-parse-bits-eq? "1e-05" 0x3ee4f8b588e368f1)
    (compiler-float-parse-bits-eq? "-0" (shl (cast 1 : u64) 63))
    (compiler-float-parse-f32-bits-eq? "1.0" 0x3f800000)
    (compiler-float-parse-f32-bits-eq? "0.1" 0x3dcccccd)
    (compiler-float-parse-f32-bits-eq? "0.10000000149011612" 0x3dcccccd)
    (compiler-float-parse-f32-bits-eq? "-0" 0x80000000)
    (compiler-finite-cast-u64-f32-bits-eq?
      (cast 9223372586610589695 : u64)
      (cast 0x5f000000 : u32))
    (compiler-finite-cast-u64-f32-bits-eq?
      (cast 9223372586610589696 : u64)
      (cast 0x5f000000 : u32))
    (compiler-finite-cast-u64-f32-bits-eq?
      (cast 9223372586610589697 : u64)
      (cast 0x5f000001 : u32))
    (match (compiler-float-parse-f64-bits "1e+309")
      [(CompilerFloatSomeBits _) false]
      [(CompilerFloatNoBits) true])
    (match (compiler-float-parse-f32-bits "3.5e+38")
      [(CompilerFloatSomeBits _) false]
      [(CompilerFloatNoBits) true])
    (compiler-float-decimal-syntax? "1e+309")
    (not (compiler-float-decimal-syntax? "not-a-float"))
    (not (compiler-float-decimal-syntax? "1."))
    (match (compiler-float-parse-f64 "not-a-float")
      [(CompilerFloatSomeF64 _) false]
      [(CompilerFloatNoF64) true])))