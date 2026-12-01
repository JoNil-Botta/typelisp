;; Lifetimes that reach a macro through caller operands keep the caller's
;; binding, and lifetimes a template binds for itself keep working (#9722).
(import lm)

(lm.gen-pick pick)

;; A `[T : type]` operand spelled `(& a i64)` by the caller (l7).
(define (through-type [p : (& a i64)]) : i64
  (lm.view-type (& a i64) p))

;; An expression operand whose annotation names the caller's `a`.
(define (through-expr [p : (& a i64)]) : i64
  (lm.plus-zero
    (let
      [r : (& a i64) p]
      (deref r))))

;; The template binds `s`; the caller's `s` in the operand is the parameter
;; lifetime, so the operand's reference outlives the template's local.
(define (under-template-s [p : (& s i64)]) : (& s i64)
  (lm.under-s
    (let
      [q : (& s i64) p]
      q)))

(define (under-template-s-type [p : (& s i64)]) : (& s i64)
  (lm.under-s-type (& s i64) p))

(define (main) : i64
  (let
    [v : i64 42]
    [w : i64 1]
    [a : i64 (through-type (& v))]
    [b : i64 (through-expr (& v))]
    [c : i64 (deref (under-template-s (& v)))]
    [d : i64 (deref (pick (& v) (& w)))]
    [e : i64 (lm.local-view 42)]
    [f : i64 (deref (under-template-s-type (& v)))]
    (if (and (= a 42) (= b 42) (= c 42) (= d 42) (= e 42) (= f 42))
      42
      1)))