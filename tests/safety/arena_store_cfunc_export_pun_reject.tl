;; C277 review probe (p3_export_pun): must stay E0205.
;; An exported TypeLisp function reached through a C function pointer whose C
;; signature differs from (but is ABI-compatible with) the TypeLisp one.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : bool])
  (:export-symbol "tl_probe_leak") : i64
  (set! leaked (string.append "leak-" "export"))
  (if x
    1
    0))

(define keep : (-> bool i64)
  leak)

(extern sym-leak (:symbol "tl_probe_leak") : u8)

(define (go) : i64
  (let
    [a : u64
      (unsafe
        (ptr->int (ptr-addr-of sym-leak)))]
    [f : (CFunc non-null (-> u64 i64))
      (unsafe
        (ptr-read
          (ptr-cast (ptr-addr-of a) : (Ptr (CFunc non-null (-> u64 i64))))))]
    (f (cast 1 : u64))))

(define (main) : i64
  (with-scratch (go)))