;; Tail calls whose caller and callee return types differ only in lifetime
;; spelling share the exact same ABI layout and sret slot (#9488), so lowering
;; emits a direct tail jump with no temporary result slot or stack frame.
(defstruct Pair
  (:lifetimes a)
  (left (& a i64))
  (right (& a i64)))

(defenum Choice
  (:lifetimes a)
  (Left (& a i64))
  (Right (& a i64) (& a i64)))

(define (make [x : (& a i64)] [n : i64]) : (Pair a)
  (if (> n 0)
    (make x (- n 1))
    (Pair x x)))

(define (wrap [y : (& b i64)] [n : i64]) : (Pair b)
  (make y n))

(define (make-choice [x : (& a i64)] [n : i64]) : (Choice a)
  (if (> n 0)
    (make-choice x (- n 1))
    (Right x x)))

(define (wrap-choice [y : (& b i64)] [n : i64]) : (Choice b)
  (make-choice y n))

(define (pick-slice [s : (& a (Slice i64))] [n : i64]) : (& a (Slice i64))
  (if (> n 0)
    (pick-slice s (- n 1))
    s))

(define (wrap-slice [s : (& b (Slice i64))] [n : i64]) : (& b (Slice i64))
  (pick-slice s n))

(define (main) : i64
  (let
    [v : i64 20]
    [p : (Pair v) (wrap (& v) 3)]
    [c : (Choice v) (wrap-choice (& v) 2)]
    [arr : (Array i64 2) (array 1 2)]
    [sv : (& arr (Slice i64)) (wrap-slice (& arr) 2)]
    [c-val : i64
      (match c
        [(Left r) (deref r)]
        [(Right l r) (+ (deref l) (deref r))])]
    (+ (- (deref p.left) 1) (+ (- c-val 20) (array-ref sv 1) (array-ref sv 0)))))