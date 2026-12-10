;; #11186: CTFE comptime rejects direct compiler-private string intrinsics in user code.
(define (main) : i64
  (comptime (__tl_string_length "hi")))