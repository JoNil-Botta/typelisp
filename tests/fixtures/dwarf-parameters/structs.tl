(defstruct Small
  (lo i16)
  (hi i32))

(defstruct Pair
  (left i64)
  (right i64))

(defstruct Large
  (head i64)
  (middle i64)
  (tail i64))

(defstruct Node
  (value i64)
  (next (Ptr Node)))

(define (probe [small : Small] [pair : Pair] [large : Large] [node : (& Node)]) : i64
  (+
    (cast small.lo : i64)
    (cast small.hi : i64)
    pair.left
    pair.right
    large.head
    large.middle
    large.tail
    node.value))

(define (stack-probe
  [a : i64]
  [b : i64]
  [c : i64]
  [d : i64]
  [e : i64]
  [f : i64]
  [stacked : Pair]) : i64
  (+ a b c d e f stacked.left stacked.right))

;; Lowering copies this written by-value argument to separate storage.
(define (written [unavailable : Large] [marker : i64]) : i64
  (set! unavailable.tail marker)
  unavailable.tail)

(define (ownership-probe [raw : (Ptr Node)] [owner : (Box Pair)]) : i64
  (let
    [taken owner]
    (+
      (unsafe
        (deref raw).value)
      (deref taken).left)))

(define (main) : i64
  (let
    [leaf
      (Node
        707
        (unsafe
          (int->ptr (cast 0 : u64) : (Ptr Node))))]
    [node
      (Node
        909
        (unsafe
          (ptr-cast (ptr-addr-of leaf) : (Ptr Node))))]
    [large (Large 304 405 506)]
    [total
      (+
        (probe
          (Small (cast -17 : i16) (cast 42005 : i32))
          (Pair 101 202)
          large
          (& node))
        (stack-probe 1 2 3 4 5 6 (Pair 1101 2202))
        (written large 604)
        (ownership-probe node.next (box (Pair 11 22))))]
    (if (= total 49061)
      0
      1)))