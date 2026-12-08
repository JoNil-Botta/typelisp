;; #10951 / #11056: root `(defstruct Aligned ...)` shadows an imported module's
;; same-named `Aligned` for `type-declared-align`, `struct-field-declared-align`,
;; and `offset-of`, while `(type dep.Aligned)` still reflects the imported struct.
(import c223_enum_type_dep as dep)

(defstruct Aligned
  (:repr c)
  (:align 8)
  (a u8)
  (b u32 (:align 8))
  (c u64))

(define (main) : i64
  (let
    [local-type-align : i64 (comptime (type-declared-align (type Aligned)))]
    [local-field-align : i64
      (comptime (struct-field-declared-align (type Aligned) 1))]
    [local-off-b : i64 (comptime (offset-of (type Aligned) b))]
    [local-off-c : i64 (comptime (offset-of (type Aligned) c))]
    [dep-type-align : i64 (comptime (type-declared-align (type dep.Aligned)))]
    [dep-field-align : i64
      (comptime (struct-field-declared-align (type dep.Aligned) 1))]
    [dep-off-b : i64 (comptime (offset-of (type dep.Aligned) b))]
    (if (and
      (= local-type-align 8)
      (= local-field-align 8)
      (= local-off-b 8)
      (= local-off-c 16)
      (= dep-type-align 0)
      (= dep-field-align 0)
      (= dep-off-b 1))
      (+
        local-type-align
        (+ local-field-align (+ local-off-b (+ local-off-c dep-off-b))))
      1)))