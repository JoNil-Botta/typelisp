;; Payload-free test placeholder. Inline-test harnesses use explicit source
;; roots instead of recompressing the compiler payload for every file.
(defenum CompilerEmbeddedStdlibPayload
  (CompilerEmbeddedStdlibPayloadNone)
  (CompilerEmbeddedStdlibPayloadSome (__tl_dyn-array u8)))

(define (compiler-embedded-stdlib-payload-lookup [_suffix : String]) : CompilerEmbeddedStdlibPayload
  (CompilerEmbeddedStdlibPayloadNone))

(define (compiler-embedded-stdlib-payload-suffix-count) : i64
  0)

(define (compiler-embedded-stdlib-payload-suffix-at [_index : i64]) : String
  "")

(define (compiler-embedded-stdlib-payload-dictionary) : (__tl_dyn-array u8)
  (__tl_make-array u8 0))