;# Generated structure-of-arrays storage for Copy records.
;#
;# `(soa.soa T)` takes a nominal Copy struct whose fields are all scalars and
;# emits a module whose `Soa` keeps one contiguous core vector per field. The
;# layout is plain SoA, independent of any SIMD gang width, so the same storage
;# serves scalar code and every runtime SPMD dispatch target.
;#
;# Each field `f` gets `f-view` and `f-view-mut`, which return ordinary
;# borrowed `Slice` views over the live prefix of that field. The views borrow
;# the `Soa` owner, so `push!`, `set!`, or `extend-from-slice!` are rejected
;# while a view is live, and `foreach` iterates a view exactly as it iterates a
;# hand-written Slice.
;#
;# `push!`, `set!`, and `extend-from-slice!` take a caller place and expand to
;# explicit `&mut` calls to their `*-ref!` helpers. `get` and `set!` convert
;# one logical record and trap on an out-of-range index before touching any
;# field. `copy-to-slice!` writes every record into a caller-owned AoS Slice
;# and traps unless its length equals `len`. Growth checks the new length and
;# its total field bytes with `stdlib.checked_size` before any field grows.
;#
;# A record declared next to the import gets one view per field:
;#
;# ```lisp test=ignore name=soa-point-sketch reason="the doc expander resolves only the example's import forms, not its local Point"
;# (import stdlib.soa)
;#
;# (defstruct Point (x f32) (y f32) (kind u32))
;#
;# (import (soa.soa Point) as point_soa)
;#
;# ;; point_soa.x-view, point_soa.y-view-mut, point_soa.kind-view, ...
;# ```
;#
;# Any visible nominal Copy record works, including an imported one. Here
;# `leb128.Decoded` holds a `bool` and two `i64` fields:
;#
;# ```typelisp
;# (import stdlib.soa)
;# (import stdlib.leb128 as leb128)
;#
;# (import (soa.soa leb128.Decoded) as decoded_soa)
;#
;# (define (main) : i64
;#   (let
;#     [results : decoded_soa.Soa (decoded_soa.new)]
;#     (decoded_soa.push! results (leb128.Decoded true 300 2))
;#     (decoded_soa.push! results (leb128.Decoded true 5 3))
;#     (decoded_soa.set! results 1 (leb128.Decoded false 0 3))
;#     (let
;#       [values (decoded_soa.value-view (& results))]
;#       ;; Two records whose values are 300 and 0.
;#       (+ (length values) (array-ref values 0) (array-ref values 1)))))
;# ```
(import stdlib.comptime)

;: Bounds trap shared by generated record and bulk-conversion checks.
(extern (tl_oob_abort) : never)

;: Emit a generated structure-of-arrays module for the Copy record `T`.
;:
;: Every field must have a scalar kind (`i64`..`u8`, `f64`, `f32`, `bool`, or
;: `char`). Cleanup-owning records, empty records, and records with owner,
;: reference, array, nested-record, or function fields are rejected at
;: expansion time with the record and field named in the diagnostic.
(defmacro (soa [T : type (:kind struct)]) : Module
  (let
    [type-name : String (type-nominal-name T)]
    [count : i64 (struct-field-count T)]
    (if (type-cleanup-owning? T)
      (comptime-error
        (comptime.string-append
          "soa: record `"
          (comptime.string-append
            type-name
            "` is not a Copy record: it declares cleanup")))
      unit)
    (if (< count 1)
      (comptime-error
        (comptime.string-append
          "soa: record `"
          (comptime.string-append type-name "` has no fields")))
      unit)
    (let
      [module-name-text : String
        (comptime.string-append "stdlib.soa.generated." (type-key T))]
      [module-name : Expr (expr-var module-name-text)]
      [push-helper-name : Expr
        (comptime.expr-string
          (comptime.string-append module-name-text ".push-ref!"))]
      [set-helper-name : Expr
        (comptime.expr-string
          (comptime.string-append module-name-text ".set-ref!"))]
      [extend-helper-name : Expr
        (comptime.expr-string
          (comptime.string-append module-name-text ".extend-from-slice-ref!"))]
      [imports : comptime.ExprList (comptime.expr-list-empty)]
      [seen-kinds : comptime.ExprList (comptime.expr-list-empty)]
      [soa-fields : comptime.ExprList (comptime.expr-list-empty)]
      [allocations : comptime.ExprList (comptime.expr-list-empty)]
      [pushes : comptime.ExprList (comptime.expr-list-empty)]
      [writes : comptime.ExprList (comptime.expr-list-empty)]
      [record-writes : comptime.ExprList (comptime.expr-list-empty)]
      [views : comptime.ExprList (comptime.expr-list-empty)]
      [shared-view-fields : comptime.ExprList (comptime.expr-list-empty)]
      [mut-view-fields : comptime.ExprList (comptime.expr-list-empty)]
      [shared-view-args : comptime.ExprList (comptime.expr-list-empty)]
      [mut-view-args : comptime.ExprList (comptime.expr-list-empty)]
      [record-bytes : Expr `0]
      ;; The loop ends on field 0, whose view length is the record count.
      [first-view : Expr `unit]
      [index : i64 (- count 1)]
      ;; Walk fields last to first so consing keeps declaration order.
      (while (>= index 0)
        (let
          [field-name : String (struct-field-name T index)]
          [field-type : Expr (struct-field-type T index)]
          [kind : String (type-kind field-type)]
          ;; Each scalar kind has one literal core-vector import, shared by
          ;; every field of that kind, and the literal alias spelling of its
          ;; `Vec` type: a dotted type name built at comptime does not resolve.
          ;; The last item is the kind's `size-of` in bytes, a literal so the
          ;; template carries no type literal the native macro image rejects.
          [kind-forms : Expr
            (match kind
              ["i64"
                `(begin
                  (import (vector_mod.vector i64 core) as vec_i64)
                  vec_i64.Vec
                  vec_i64.with-capacity
                  vec_i64.push-ref!
                  vec_i64.view
                  vec_i64.view-mut
                  8)]
              ["i32"
                `(begin
                  (import (vector_mod.vector i32 core) as vec_i32)
                  vec_i32.Vec
                  vec_i32.with-capacity
                  vec_i32.push-ref!
                  vec_i32.view
                  vec_i32.view-mut
                  4)]
              ["i16"
                `(begin
                  (import (vector_mod.vector i16 core) as vec_i16)
                  vec_i16.Vec
                  vec_i16.with-capacity
                  vec_i16.push-ref!
                  vec_i16.view
                  vec_i16.view-mut
                  2)]
              ["i8"
                `(begin
                  (import (vector_mod.vector i8 core) as vec_i8)
                  vec_i8.Vec
                  vec_i8.with-capacity
                  vec_i8.push-ref!
                  vec_i8.view
                  vec_i8.view-mut
                  1)]
              ["u64"
                `(begin
                  (import (vector_mod.vector u64 core) as vec_u64)
                  vec_u64.Vec
                  vec_u64.with-capacity
                  vec_u64.push-ref!
                  vec_u64.view
                  vec_u64.view-mut
                  8)]
              ["u32"
                `(begin
                  (import (vector_mod.vector u32 core) as vec_u32)
                  vec_u32.Vec
                  vec_u32.with-capacity
                  vec_u32.push-ref!
                  vec_u32.view
                  vec_u32.view-mut
                  4)]
              ["u16"
                `(begin
                  (import (vector_mod.vector u16 core) as vec_u16)
                  vec_u16.Vec
                  vec_u16.with-capacity
                  vec_u16.push-ref!
                  vec_u16.view
                  vec_u16.view-mut
                  2)]
              ["u8"
                `(begin
                  (import (vector_mod.vector u8 core) as vec_u8)
                  vec_u8.Vec
                  vec_u8.with-capacity
                  vec_u8.push-ref!
                  vec_u8.view
                  vec_u8.view-mut
                  1)]
              ["f64"
                `(begin
                  (import (vector_mod.vector f64 core) as vec_f64)
                  vec_f64.Vec
                  vec_f64.with-capacity
                  vec_f64.push-ref!
                  vec_f64.view
                  vec_f64.view-mut
                  8)]
              ["f32"
                `(begin
                  (import (vector_mod.vector f32 core) as vec_f32)
                  vec_f32.Vec
                  vec_f32.with-capacity
                  vec_f32.push-ref!
                  vec_f32.view
                  vec_f32.view-mut
                  4)]
              ["bool"
                `(begin
                  (import (vector_mod.vector bool core) as vec_bool)
                  vec_bool.Vec
                  vec_bool.with-capacity
                  vec_bool.push-ref!
                  vec_bool.view
                  vec_bool.view-mut
                  1)]
              ["char"
                `(begin
                  (import (vector_mod.vector char core) as vec_char)
                  vec_char.Vec
                  vec_char.with-capacity
                  vec_char.push-ref!
                  vec_char.view
                  vec_char.view-mut
                  1)]
              [_
                (comptime-error
                  (comptime.string-append
                    "soa: field `"
                    (comptime.string-append
                      type-name
                      (comptime.string-append
                        "."
                        (comptime.string-append
                          field-name
                          (comptime.string-append
                            "` has unsupported type kind `"
                            (comptime.string-append
                              kind
                              "`; generated SoA fields must be Copy scalars")))))))])]
          [kind-items : comptime.ExprList
            (match kind-forms
              [(Expr.Begin items) items]
              [_ (comptime-error "soa: internal field import shape")])]
          [import-form : Expr (comptime.expr-list-nth kind-items 0)]
          [vec-type : Expr (comptime.expr-list-nth kind-items 1)]
          [vec-with-capacity : Expr (comptime.expr-list-nth kind-items 2)]
          [vec-push : Expr (comptime.expr-list-nth kind-items 3)]
          [vec-view : Expr (comptime.expr-list-nth kind-items 4)]
          [vec-view-mut : Expr (comptime.expr-list-nth kind-items 5)]
          [field-bytes : Expr (comptime.expr-list-nth kind-items 6)]
          [import-seen? : bool false]
          [seen-index : i64 0]
          (while (< seen-index (comptime.expr-list-length seen-kinds))
            (if (string-eq
              kind
              (comptime.expr-string-value
                (comptime.expr-list-nth seen-kinds seen-index)))
              (set! import-seen? true)
              unit)
            (set! seen-index (+ seen-index 1)))
          (if import-seen?
            unit
            (begin
              (set!
                seen-kinds
                (comptime.expr-list-cons (comptime.expr-string kind) seen-kinds))
              (set! imports (comptime.expr-list-cons import-form imports))))
          (let
            [field : Expr (expr-var field-name)]
            [soa-field : Expr (comptime.expr-struct-get `s field-name)]
            [record-field : Expr (comptime.expr-struct-get `record field-name)]
            [view-name : Expr
              (expr-var (comptime.string-append field-name "-view"))]
            [view-mut-name : Expr
              (expr-var (comptime.string-append field-name "-view-mut"))]
            (set!
              soa-fields
              (comptime.expr-list-cons `(,field ,vec-type) soa-fields))
            (set!
              allocations
              (comptime.expr-list-cons
                `(,vec-with-capacity capacity)
                allocations))
            (set!
              pushes
              (comptime.expr-list-cons
                `(,vec-push (&mut ,soa-field) ,record-field)
                pushes))
            (set!
              writes
              (comptime.expr-list-cons
                `(set!
                  (array-ref (,vec-view-mut (&mut ,soa-field)) index)
                  ,record-field)
                writes))
            (set!
              record-writes
              (comptime.expr-list-cons
                `(set!
                  ,record-field
                  (array-ref (,vec-view (& ,soa-field)) index))
                record-writes))
            (set!
              shared-view-fields
              (comptime.expr-list-cons
                `(,field (& source (Slice ,field-type)))
                shared-view-fields))
            (set!
              mut-view-fields
              (comptime.expr-list-cons
                `(,field (&mut source (Slice ,field-type)))
                mut-view-fields))
            (set!
              shared-view-args
              (comptime.expr-list-cons
                `(,vec-view (& ,soa-field))
                shared-view-args))
            (set!
              mut-view-args
              (comptime.expr-list-cons
                `(,vec-view-mut (&mut ,soa-field))
                mut-view-args))
            (set!
              views
              (comptime.expr-list-cons
                `(define (,view-name [s : (& source Soa)]) : (&
                    source
                    (Slice ,field-type))
                  (,vec-view (& ,soa-field)))
                (comptime.expr-list-cons
                  `(define (,view-mut-name [s : (&mut source Soa)]) : (&mut
                      source
                      (Slice ,field-type))
                    (,vec-view-mut (&mut ,soa-field)))
                  views)))
            (set! record-bytes `(+ ,field-bytes ,record-bytes))
            (set! first-view vec-view)
            (set! index (- index 1)))))
      (let
        [first-field : Expr
          (comptime.expr-struct-get `s (struct-field-name T 0))]
        ;; Every field is a scalar, so zeroed storage is a valid record and
        ;; no constructor lookup is needed in the generated module.
        [record-expr : Expr
          `(let
            [record : ,T (array-ref (make-array ,T 1) 0)]
            ,@record-writes
            record)]
        `(begin
          (module ,module-name)
          (import stdlib.checked_size as checked_size)
          (import stdlib.vector as vector_mod)
          ,@imports
          (defstruct Soa
            ,@soa-fields)
          ;; Bytes one record occupies across every field vector.
          (define (record-bytes) : i64
            ,record-bytes)
          ;; Abort unless `count` records fit every field's storage.
          (define (check-count [count : i64]) : i64
            (checked_size.elements count (record-bytes)))
          (define (with-capacity [capacity : i64]) : Soa
            (check-count capacity)
            (Soa ,@allocations))
          (define (new) : Soa
            (with-capacity 4))
          ;; Every field vector holds the same number of records.
          (define (len [s : (& s Soa)]) : i64
            (array-length (,first-view (& ,first-field))))
          (define (check-index [s : (& s Soa)] [index : i64]) : unit
            (when
              (>= (cast index : u64) (cast (len s) : u64))
              (stdlib.soa.tl_oob_abort)))
          (define (push-ref! [s : (&mut s Soa)] [record : ,T]) : unit
            (check-count (checked_size.add (len s) 1))
            ,@pushes)
          (define (get [s : (& s Soa)] [index : i64]) : ,T
            (check-index s index)
            ,record-expr)
          (define (set-ref! [s : (&mut s Soa)] [index : i64] [record : ,T]) : unit
            (check-index s index)
            ,@writes)
          ;; Append AoS records after proving the final length is representable.
          (define (extend-from-slice-ref!
            [s : (&mut s Soa)]
            [records : (& records (Slice ,T))]) : unit
            (let
              [count : i64 (array-length records)]
              [index : i64 0]
              (check-count (checked_size.add (len s) count))
              (while (< index count)
                (push-ref! s (array-ref records index))
                (set! index (+ index 1)))))
          ;; Write every record into `out` only when it holds exactly `len`.
          (define (copy-to-slice! [s : (& s Soa)] [out : (&mut out (Slice ,T))]) : unit
            (let
              [count : i64 (len s)]
              [index : i64 0]
              (when (!= (array-length out) count) (stdlib.soa.tl_oob_abort))
              (while (< index count)
                (set! (array-ref out index) ,record-expr)
                (set! index (+ index 1)))))
          ,@views
          ;; Every field's view at once; field paths borrow disjointly, so a
          ;; kernel can read some fields while it writes others.
          (defstruct Views
            (:lifetimes source)
            ,@shared-view-fields)
          (defstruct ViewsMut
            (:lifetimes source)
            ,@mut-view-fields)
          (define (views [s : (& source Soa)]) : (Views source)
            (Views ,@shared-view-args))
          (define (views-mut [s : (&mut source Soa)]) : (ViewsMut source)
            (ViewsMut ,@mut-view-args))
          (defmacro (push! [place : Expr] [record : Expr]) : unit
            (expr-mut-call1 (expr-var ,push-helper-name) place record))
          (defmacro (,(comptime.expr-var "set!")
            [place : Expr]
            [index : Expr]
            [record : Expr]) : unit
            (expr-mut-call2 (expr-var ,set-helper-name) place index record))
          (defmacro (extend-from-slice! [place : Expr] [records : Expr]) : unit
            (expr-mut-call1 (expr-var ,extend-helper-name) place records)))))))