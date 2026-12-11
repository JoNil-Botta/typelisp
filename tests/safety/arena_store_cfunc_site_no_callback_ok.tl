;; C292 control: callback-free C function pointers (parameter, local binding,
;; extern data) called directly inside `with-scratch` while no leaker reaches
;; foreign code; admitted.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(extern cb (:symbol "probe_cb") : (CFunc non-null (-> i32 i32)))

(define (run [f : (CFunc non-null (-> i32 i32))]) : i32
  (with-scratch (f (cast 1 : i32))))

(define (main) : i64
  (leak 1)
  (run cb)
  (let
    [f : (CFunc non-null (-> i32 i32)) cb]
    (with-scratch (f (cast 2 : i32))))
  (with-scratch (cb (cast 3 : i32)))
  0)