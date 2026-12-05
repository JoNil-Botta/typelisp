(import stdlib.ffi)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.string)

(define (main) : i64
  (let
    [mode : String (io.arg 1)]
    (cond
      [(string.eq mode "ok-tag")
        (ffi.test-assert-copy-ok (FfiCStringCopyOk 4) 3)]
      [(string.eq mode "short-tag")
        (ffi.test-assert-too-small (FfiCStringBufferTooSmall 2) 3)]
      [(string.eq mode "nul-tag")
        (ffi.test-assert-interior-nul (FfiCStringCopyOk 1))]
      [(string.eq mode "byte") (ffi.test-assert-u8-eq (cast 255 : u8) 0)]
      [(string.eq mode "profile") (profile.test-assert false)]
      [else
        (ffi.test-assert-copy-ok (FfiCStringCopyOk 1) 1)
        (ffi.test-assert-too-small (FfiCStringBufferTooSmall 2) 2)
        (ffi.test-assert-interior-nul (FfiCStringInteriorNul))
        (ffi.test-assert-u8-eq (cast 255 : u8) 255)
        (profile.test-assert true)])
    42))