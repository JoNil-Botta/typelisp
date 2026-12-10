;; compiler_float_tests.tl - Self-test for compiler_float.tl: decimal parsing
;; and finite-cast folding checked against exact IEEE-754 bit patterns.
(import compiler_float as cfloat)

(define (compiler-finite-cast-u64-f32-bits-eq? [value : u64] [want : u32]) : bool
  (match (cfloat.compiler-finite-cast-fold
    (CompilerFiniteCastInputI64 (cast value : i64))
    (U64)
    (F32))
    [(CompilerFiniteCastResultF32 rounded)
      (= (cfloat.compiler-float-f32-bits (cast rounded : f32)) want)]
    [_ false]))

(define (compiler-float-self-test) : bool
  (and
    (cfloat.compiler-float-parse-bits-eq? "0.1" 0x3fb999999999999a)
    (cfloat.compiler-float-parse-bits-eq?
      "0.10000000000000001"
      0x3fb999999999999a)
    (cfloat.compiler-float-parse-bits-eq?
      "0.10000000000000002"
      0x3fb999999999999b)
    (cfloat.compiler-float-parse-bits-eq?
      "9007199254740993.0"
      0x4340000000000000)
    (cfloat.compiler-float-parse-bits-eq? "1e+17" 0x4376345785d8a000)
    (cfloat.compiler-float-parse-bits-eq? "1e-05" 0x3ee4f8b588e368f1)
    (cfloat.compiler-float-parse-bits-eq? "-0" (shl (cast 1 : u64) 63))
    (cfloat.compiler-float-parse-f32-bits-eq? "1.0" 0x3f800000)
    (cfloat.compiler-float-parse-f32-bits-eq? "0.1" 0x3dcccccd)
    (cfloat.compiler-float-parse-f32-bits-eq? "0.10000000149011612" 0x3dcccccd)
    (cfloat.compiler-float-parse-f32-bits-eq? "-0" 0x80000000)
    (compiler-finite-cast-u64-f32-bits-eq?
      (cast 9223372586610589695 : u64)
      (cast 0x5f000000 : u32))
    (compiler-finite-cast-u64-f32-bits-eq?
      (cast 9223372586610589696 : u64)
      (cast 0x5f000000 : u32))
    (compiler-finite-cast-u64-f32-bits-eq?
      (cast 9223372586610589697 : u64)
      (cast 0x5f000001 : u32))
    (match (cfloat.compiler-float-parse-f64-bits "1e+309")
      [(CompilerFloatSomeBits _) false]
      [(CompilerFloatNoBits) true])
    (match (cfloat.compiler-float-parse-f32-bits "3.5e+38")
      [(CompilerFloatSomeBits _) false]
      [(CompilerFloatNoBits) true])
    (cfloat.compiler-float-decimal-syntax? "1e+309")
    (not (cfloat.compiler-float-decimal-syntax? "not-a-float"))
    (not (cfloat.compiler-float-decimal-syntax? "1."))
    (match (cfloat.compiler-float-parse-f64 "not-a-float")
      [(CompilerFloatSomeF64 _) false]
      [(CompilerFloatNoF64) true])))