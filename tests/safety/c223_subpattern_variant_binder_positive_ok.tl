;; #10953 positive control: `(A)` in enum payload matches variant `A`, renamed
;; binders work in struct/fields/box/tuple/array/borrowed/slice sub-patterns, and a
;; binder spelling a variant of an unrelated enum is still allowed.
(defenum C
  (A)
  (B))

(defenum Other
  (Z))

(defenum WrapDirect
  (WD C))

(defenum WrapBox
  (WB (Box C)))

(defstruct S
  (c C)
  (n i64))

(define (c-val [c : C]) : i64
  (match c
    [A 1]
    [B 2]))

(define (main) : i64
  (let
    [p1 : i64
      (match (WD A)
        [(WD (A)) 3]
        [(WD (B)) 0])]
    [p2 : i64
      (match (WB (box B))
        [(WB (box c)) (c-val c)])]
    [s1 : S (S B 4)]
    [p3 : i64
      (match (& s1)
        [(S Z n) (+ (c-val Z) n)])]
    [p4 : i64
      (match s1
        [(fields [c c] n) (+ (c-val c) n)])]
    [tup : (Tuple C i64) (tuple A 5)]
    [p5 : i64
      (match tup
        [(tuple c n) (+ (c-val c) n)])]
    [arr : (Array C 2) (array A B)]
    [p6 : i64
      (match (& arr)
        [(slice head & _) (c-val head)])]
    [p7 : i64
      (match arr
        [(array x y) (+ (c-val x) (c-val y))])]
    (+ p1 (+ p2 (+ p3 (+ p4 (+ p5 (+ p6 p7))))))))