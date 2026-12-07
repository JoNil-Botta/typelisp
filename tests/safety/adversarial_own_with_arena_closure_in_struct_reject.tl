;; A closure built in with-arena must not escape inside a struct.
(import stdlib.string)

(defstruct Holder
  (f (-> i64)))

(define (main) : i64
  (let
    [n : i64 41]
    [h : Holder
      (with-arena
        r
        (Holder
          (lambda () : i64
            (+ n 1))))]
    [u : String (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
    (h.f)))