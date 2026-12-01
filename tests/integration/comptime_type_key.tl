(import stdlib.string)
(import stdlib.comptime)
(import stdlib.option)
(import comptime_layout_imported_dep as left)
(import comptime_layout_imported_dep as same)
(import comptime_layout_imported_other as right)
(import comptime_type_key_owner as branded)

(defstruct A
  (value i64))

;; The former underscore join gave both tuple shapes the same key.
;; lint-allow: type-name-case
(defstruct A_ptr_i64
  (value i64))

(import (option.option (Tuple A (Ptr i64))) as two_member)
(import (option.option (Tuple A_ptr_i64)) as one_member)

(defstruct Wrapper
  (:lifetimes source)
  (view (branded.View source)))

(defmacro (field-key [T : type]) : comptime.Expr
  (comptime.expr-string (type-key (struct-field-type T 0))))

(defmacro (owner-of [T : type]) : comptime.Expr
  (comptime.expr-string (type-nominal-module T)))

(defmacro (key-of [T : type]) : comptime.Expr
  (comptime.expr-string (type-key T)))

(define (main) : i64
  (let
    [two : String (key-of (Tuple A (Ptr i64)))]
    [one : String (key-of (Tuple A_ptr_i64))]
    [left-key : String (key-of (Tuple left.Point))]
    [alias-key : String (key-of (Tuple same.Point))]
    [right-key : String (key-of (Tuple right.Point))]
    (cond
      [(string.eq two one) 1]
      [(not (string.eq left-key alias-key)) 2]
      [(string.eq left-key right-key) 3]
      [(string.eq (owner-of two_member.Option) (owner-of one_member.Option)) 4]
      [(not
          (string.eq
            (field-key (type (Wrapper source)))
            (key-of (type (branded.View source)))))
        5]
      [(string.eq
          (key-of (type (branded.View source)))
          (key-of (type (branded.View other))))
        6]
      [(string.eq
          (key-of (CFunc nullable (-> i64 i64)))
          (key-of (CFunc non-null (-> i64 i64))))
        7]
      [else 42])))