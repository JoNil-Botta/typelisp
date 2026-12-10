;; #11186: user declaration macro emitting a compiler-private intrinsic is rejected.
(import stdlib.comptime)

(defmacro (gen-len) : Decls
  `(define (bad-len [s : String]) : i64
    (__tl_string_length s)))

(gen-len)

(define (main) : i64
  (bad-len "hi"))