;; Layout macros over a `[T : type]` operand, defined here and expanded in
;; another module (#8105). `Owned` holds a functor instance; this module's own
;; folds over it are the answers the expanding module must agree with.
(import stdlib.comptime)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)

(defstruct Owned
  (pre u8)
  (f ints.Vec)
  (post u8))

(defmacro (size-of-operand [T : type]) : i64
  (comptime.expr-int (size-of T)))

(defmacro (align-of-operand [T : type]) : i64
  (comptime.expr-int (comptime (align-of T))))

(defmacro (post-offset [T : type (:kind struct)]) : i64
  (comptime.expr-int (offset-of T post)))

;; Emits the fold instead of its value, so the expanding module evaluates it.
(defmacro (size-of-fold [T : type]) : i64
  `(comptime (size-of (type ,T))))

(define (owned-size) : i64
  (comptime (size-of (type Owned))))

(define (owned-post) : i64
  (comptime (offset-of (type Owned) post)))