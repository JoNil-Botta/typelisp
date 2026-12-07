;# Test-bootstrap-safe String concatenation macro.
;#
;# Published stage0 compilers have a hardcoded fast path for `stdlib.str_cat`
;# while compiling `(test ...)` harnesses. This module intentionally uses a
;# different module name so internal selfhost tests run the checked-in macro
;# body below.
(import stdlib.comptime)
(import stdlib.string)

;: Internal long-call step used by the `str-cat` expansion for six or more
;: operands.
;:
;: `carrier` wraps all operands in a marker call so each step reads the next
;: operand by index (`expr-list-nth`) instead of copying a shrinking tail.
;: `count` is the operand count and `index` is the first index to keep. The
;: body copies the operand references, each wrapped in `str-cat-part`, into a
;: fresh list and emits one `stdlib.string.concat-all` call over one borrowed
;: fixed array of the operands, so each part is one stack store instead of a
;: heap pack store.
(defmacro (str-cat-pack
  [carrier : comptime.Expr]
  [count : comptime.Expr]
  [index : comptime.Expr]) : comptime.Expr
  (match index
    [(comptime.Expr.Int stop)
      (match count
        [(comptime.Expr.Int n)
          (match carrier
            [(comptime.Expr.Call _ elems)
              (let
                [cursor : i64 n]
                [parts : comptime.ExprList (comptime.expr-list-empty)]
                (while (> cursor stop)
                  (set! cursor (- cursor 1))
                  (set!
                    parts
                    (comptime.expr-list-cons
                      `(str-cat-part ,(comptime.expr-list-nth elems cursor))
                      parts)))
                `(stdlib.string.concat-all (& (array ,@parts))))]
            [_ carrier])]
        [_ carrier])]
    [_ carrier]))

;: Return one operand as a `String` value.
;:
;: A `String` operand expands unchanged; any other operand is copied into a
;: fresh active-arena String.
(defmacro (str-cat-one [arg : comptime.Expr]) : String
  (match (type-kind (comptime.expr-type arg))
    ["string" arg]
    [_ `(stdlib.string.copy ,arg)]))

;: Return one operand of a six-or-more-operand call as an element of the
;: `concat-all` fixed array.
;:
;: A `String` or arena-tagged operand expands unchanged; a borrowed view is
;: copied, since one fixed array cannot hold views of differently lived owners.
(defmacro (str-cat-part [arg : comptime.Expr]) : String
  (match (type-kind (comptime.expr-type arg))
    ["string" arg]
    ["region" arg]
    [_ `(stdlib.string.copy ,arg)]))

;: Concatenate three classified operands.
;:
;: Plain `String` operands move into the owned helper. A borrowed view or an
;: operand tagged with a scoped arena region selects the borrowed helper, which
;: borrows every operand for the call, so the operand never leaves its owner.
(defmacro (str-cat-three
  [a : comptime.Expr]
  [b : comptime.Expr]
  [c : comptime.Expr]) : String
  (let
    [owned : bool true]
    (if (string-eq (type-kind (comptime.expr-type a)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type b)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type c)) "string")
      unit
      (set! owned false))
    (if owned
      `(stdlib.string.concat3 ,a ,b ,c)
      `(stdlib.string.concat3-borrowed ,a ,b ,c))))

;: Concatenate four classified operands; see `str-cat-three`.
(defmacro (str-cat-four
  [a : comptime.Expr]
  [b : comptime.Expr]
  [c : comptime.Expr]
  [d : comptime.Expr]) : String
  (let
    [owned : bool true]
    (if (string-eq (type-kind (comptime.expr-type a)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type b)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type c)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type d)) "string")
      unit
      (set! owned false))
    (if owned
      `(stdlib.string.concat4 ,a ,b ,c ,d)
      `(stdlib.string.concat4-borrowed ,a ,b ,c ,d))))

;: Concatenate five classified operands; see `str-cat-three`.
(defmacro (str-cat-five
  [a : comptime.Expr]
  [b : comptime.Expr]
  [c : comptime.Expr]
  [d : comptime.Expr]
  [e : comptime.Expr]) : String
  (let
    [owned : bool true]
    (if (string-eq (type-kind (comptime.expr-type a)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type b)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type c)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type d)) "string")
      unit
      (set! owned false))
    (if (string-eq (type-kind (comptime.expr-type e)) "string")
      unit
      (set! owned false))
    (if owned
      `(stdlib.string.concat5 ,a ,b ,c ,d ,e)
      `(stdlib.string.concat5-borrowed ,a ,b ,c ,d ,e))))

;: Concatenate any number of string operands into a fresh active-arena String.
;:
;: Each operand is a `String`, a borrowed `(& str)` view, or a value owned by
;: a scoped arena. With no operands it expands to `""`. When every operand is
;: a plain `String`, one operand expands unchanged, two to five operands move
;: into direct one-allocation owned helpers, and six or more become one
;: borrowed fixed array copied by `stdlib.string.concat-all`. Two to five
;: operands that include a borrowed or arena-tagged operand use the borrowed
;: helpers instead, which borrow every operand for the call; a temporary lives
;: until the call returns, and the result is a fresh String that keeps no
;: borrow. A single non-`String` operand, and a borrowed view among six or more
;: operands, is copied.
(defmacro (str-cat [args : comptime.Expr ...]) : String
  (match (comptime.expr-list-length args)
    [0 `""]
    [1 `(str-cat-one ,(comptime.expr-list-nth args 0))]
    [2
      `(str-cat-three
        ,(comptime.expr-list-nth args 0)
        ,(comptime.expr-list-nth args 1)
        "")]
    [3
      `(str-cat-three
        ,(comptime.expr-list-nth args 0)
        ,(comptime.expr-list-nth args 1)
        ,(comptime.expr-list-nth args 2))]
    [4
      `(str-cat-four
        ,(comptime.expr-list-nth args 0)
        ,(comptime.expr-list-nth args 1)
        ,(comptime.expr-list-nth args 2)
        ,(comptime.expr-list-nth args 3))]
    [5
      `(str-cat-five
        ,(comptime.expr-list-nth args 0)
        ,(comptime.expr-list-nth args 1)
        ,(comptime.expr-list-nth args 2)
        ,(comptime.expr-list-nth args 3)
        ,(comptime.expr-list-nth args 4))]
    [n `(str-cat-pack (__str-cat-args ,@args) ,(comptime.expr-int n) 0)]))

;: Concatenate operands while accepting fixed-arity scoped-region variables.
;:
;: Fixed arities capture raw expressions so syntax inspection retains literal
;: provenance. Calls made only from literals and variables use borrowed helpers,
;: allowing current-region variables. Any other call is classified as in
;: `str-cat`: plain `String` operands keep the owned-helper expansion so rvalue
;: and conditional callers retain their existing temporary-lifetime behavior,
;: and a borrowed or arena-owned operand selects the borrowed helpers.
(defmacro (str-cat-scoped [args : comptime.Expr ...]) : String
  (match (comptime.expr-list-length args)
    [0 `""]
    [1 `(str-cat-one ,(comptime.expr-list-nth args 0))]
    [2
      (let
        [arg0 : comptime.Expr (comptime.expr-list-nth args 0)]
        [arg1 : comptime.Expr (comptime.expr-list-nth args 1)]
        [arg0-borrowable : bool
          (if (comptime.expr-string? arg0)
            true
            (match arg0
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg1-borrowable : bool
          (if (comptime.expr-string? arg1)
            true
            (match arg1
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [all-borrowable : bool true]
        (if arg0-borrowable
          unit
          (set! all-borrowable false))
        (if arg1-borrowable
          unit
          (set! all-borrowable false))
        (if all-borrowable
          `(stdlib.string.concat3-borrowed ,arg0 ,arg1 "")
          `(str-cat-three ,arg0 ,arg1 "")))]
    [3
      (let
        [arg0 : comptime.Expr (comptime.expr-list-nth args 0)]
        [arg1 : comptime.Expr (comptime.expr-list-nth args 1)]
        [arg2 : comptime.Expr (comptime.expr-list-nth args 2)]
        [arg0-borrowable : bool
          (if (comptime.expr-string? arg0)
            true
            (match arg0
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg1-borrowable : bool
          (if (comptime.expr-string? arg1)
            true
            (match arg1
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg2-borrowable : bool
          (if (comptime.expr-string? arg2)
            true
            (match arg2
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [all-borrowable : bool true]
        (if arg0-borrowable
          unit
          (set! all-borrowable false))
        (if arg1-borrowable
          unit
          (set! all-borrowable false))
        (if arg2-borrowable
          unit
          (set! all-borrowable false))
        (if all-borrowable
          `(stdlib.string.concat3-borrowed ,arg0 ,arg1 ,arg2)
          `(str-cat-three ,arg0 ,arg1 ,arg2)))]
    [4
      (let
        [arg0 : comptime.Expr (comptime.expr-list-nth args 0)]
        [arg1 : comptime.Expr (comptime.expr-list-nth args 1)]
        [arg2 : comptime.Expr (comptime.expr-list-nth args 2)]
        [arg3 : comptime.Expr (comptime.expr-list-nth args 3)]
        [arg0-borrowable : bool
          (if (comptime.expr-string? arg0)
            true
            (match arg0
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg1-borrowable : bool
          (if (comptime.expr-string? arg1)
            true
            (match arg1
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg2-borrowable : bool
          (if (comptime.expr-string? arg2)
            true
            (match arg2
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg3-borrowable : bool
          (if (comptime.expr-string? arg3)
            true
            (match arg3
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [all-borrowable : bool true]
        (if arg0-borrowable
          unit
          (set! all-borrowable false))
        (if arg1-borrowable
          unit
          (set! all-borrowable false))
        (if arg2-borrowable
          unit
          (set! all-borrowable false))
        (if arg3-borrowable
          unit
          (set! all-borrowable false))
        (if all-borrowable
          `(stdlib.string.concat4-borrowed ,arg0 ,arg1 ,arg2 ,arg3)
          `(str-cat-four ,arg0 ,arg1 ,arg2 ,arg3)))]
    [5
      (let
        [arg0 : comptime.Expr (comptime.expr-list-nth args 0)]
        [arg1 : comptime.Expr (comptime.expr-list-nth args 1)]
        [arg2 : comptime.Expr (comptime.expr-list-nth args 2)]
        [arg3 : comptime.Expr (comptime.expr-list-nth args 3)]
        [arg4 : comptime.Expr (comptime.expr-list-nth args 4)]
        [arg0-borrowable : bool
          (if (comptime.expr-string? arg0)
            true
            (match arg0
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg1-borrowable : bool
          (if (comptime.expr-string? arg1)
            true
            (match arg1
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg2-borrowable : bool
          (if (comptime.expr-string? arg2)
            true
            (match arg2
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg3-borrowable : bool
          (if (comptime.expr-string? arg3)
            true
            (match arg3
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [arg4-borrowable : bool
          (if (comptime.expr-string? arg4)
            true
            (match arg4
              [(comptime.Expr.Var _) true]
              [_ false]))]
        [all-borrowable : bool true]
        (if arg0-borrowable
          unit
          (set! all-borrowable false))
        (if arg1-borrowable
          unit
          (set! all-borrowable false))
        (if arg2-borrowable
          unit
          (set! all-borrowable false))
        (if arg3-borrowable
          unit
          (set! all-borrowable false))
        (if arg4-borrowable
          unit
          (set! all-borrowable false))
        (if all-borrowable
          `(stdlib.string.concat5-borrowed ,arg0 ,arg1 ,arg2 ,arg3 ,arg4)
          `(str-cat-five ,arg0 ,arg1 ,arg2 ,arg3 ,arg4)))]
    [n `(str-cat-pack (__str-cat-args ,@args) ,(comptime.expr-int n) 0)]))