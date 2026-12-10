;; Native SPMD lane widths per numeric lane and backend, shared by lowering.
;; No IR values or target register halves belong here.
(import compiler_spmd_numeric_policy as numeric)

;; Backend is a closed enum: unsupported modes cannot reach this table. ABI
;; selection stays in the lowerer, so Linux/Windows share this exact table.
(define (compiler-spmd-native-lanes
  [backend : numeric.CompilerSpmdNumericBackend]
  [lane : numeric.CompilerSpmdNumericLane]) : i64
  (let
    [bytes : i64
      (match lane
        [(or (I8) (U8)) 1]
        [(or (I16) (U16)) 2]
        [(or (I32) (U32) (F32)) 4]
        [(or (I64) (U64) (F64)) 8]
        [(or (Bool) (Char) (Other)) 0])]
    (if (= bytes 0)
      0
      (match backend
        [(Scalar) 1]
        [(Sse2) (/ 16 bytes)]
        [(Avx2) (/ 32 bytes)]
        [(Avx512) (/ 64 bytes)]))))