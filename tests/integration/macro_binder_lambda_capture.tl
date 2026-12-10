;; macro_binder_lambda_capture.tl - a macro-introduced binder never stands in
;; for a caller binder of the same spelling when a lambda captures (#10963).
(import stdlib.string)

(defmacro (shadow-x [e : Expr]) : Expr
  `(let
    [x : i64 999]
    ,e))

;; The macro's lambda captures the macro's `x`; the caller's captures its own.
(defmacro (shadow-add [e : Expr]) : Expr
  `(let
    [x : i64 9]
    (+
      ((lambda () : i64
          x))
      ,e)))

(defmacro (keep-s [e : Expr]) : Expr
  `(let
    [s : String (string.copy "zzzzzz")]
    ,e))

;; #10963: the caller's lambda captures the caller's `x`.
(define (caller-capture) : i64
  (let
    [x : i64 4]
    (shadow-x
      ((lambda () : i64
          x)))))

;; Real hygiene: the macro binder does not capture the caller's `x`.
(define (caller-read) : i64
  (let
    [x : i64 4]
    (shadow-x x)))

(define (both-capture) : i64
  (let
    [x : i64 4]
    (shadow-add
      ((lambda () : i64
          x)))))

(define (owned-capture) : i64
  (let
    [s : String (string.copy "abc")]
    (keep-s
      ((lambda () : i64
          (string.string-length (& s)))))))

(define (main) : i64
  (+ (caller-capture) (caller-read) (both-capture) (owned-capture)))