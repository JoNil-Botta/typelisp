;; Layout macros with a `[T : type]` operand, defined in another module, agree
;; with that module's own folds, with this module's folds and with runtime
;; addresses, for the defining module's type that holds a functor instance and
;; for the instance type itself (#8105).
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import layout_macros as layout)
(import (vector.vector i64 core) as ints)

(defmacro (address [place : Expr]) : Expr
  `(unsafe
    (cast (ptr->int (ptr-cast (ptr-addr-of ,place) : (Ptr u8))) : i64)))

(define (ok [consistent : bool]) : String
  (if consistent
    "ok"
    "MISMATCH"))

(define (main) : i64
  (let
    [owned (array (layout.Owned 1 (ints.new) 2) (layout.Owned 3 (ints.new) 4))]
    [owned-base : i64 (address (array-ref owned 0))]
    [owned-post : i64 (- (address (array-ref owned 0).post) owned-base)]
    [owned-stride : i64 (- (address (array-ref owned 1)) owned-base)]
    (io.print-format
      "owned {} {} {}\n"
      (string.int->string (layout.post-offset layout.Owned))
      (string.int->string (layout.size-of-operand layout.Owned))
      (ok
        (and
          (= (layout.post-offset layout.Owned) (layout.owned-post))
          (= (layout.size-of-operand layout.Owned) (layout.owned-size))
          (= (layout.size-of-fold layout.Owned) (layout.owned-size))
          (= (layout.post-offset layout.Owned) owned-post)
          (= (layout.size-of-operand layout.Owned) owned-stride)
          (=
            (layout.align-of-operand layout.Owned)
            (comptime (align-of (type layout.Owned))))
          (= (comptime (offset-of (type layout.Owned) post)) owned-post))))
    (io.print-format
      "instance {} {} {}\n"
      (string.int->string (layout.size-of-operand ints.Vec))
      (string.int->string (layout.align-of-operand ints.Vec))
      (ok
        (and
          (=
            (layout.size-of-operand ints.Vec)
            (comptime (size-of (type ints.Vec))))
          (=
            (layout.align-of-operand ints.Vec)
            (comptime (align-of (type ints.Vec))))
          (=
            (layout.size-of-fold ints.Vec)
            (comptime (size-of (type ints.Vec)))))))
    0))