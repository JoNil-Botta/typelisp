(import stdlib.io)

(defstruct PackAccState
  (total i64)
  (hits i64))

;; (a) Loop-invariant >6-word callee with mixed i64, f64, thin &mut, and
;; borrowed slice params (bias/scale are runtime values so they pack too), plus an early-return fast path exercising NCD unpack
;; placement (cold-arm params stay unloaded on the fast path).
(define (loop-worker
  [xs : (& (Slice i64))]
  [ys : (& (Slice i64))]
  [out : (&mut (Slice i64))]
  [st : (&mut PackAccState)]
  [bias : i64]
  [scale : f64]
  [idx : i64]
  [mode : i64]) : i64
  (if (= mode 0)
    (let
      [v : i64 (+ (array-ref xs idx) bias)]
      (set! st.hits (+ st.hits 1))
      v)
    (let
      [a : i64 (array-ref xs idx)]
      [b : i64 (array-ref ys idx)]
      [k : i64 0]
      [s : i64 0]
      (while (< k (+ mode 2))
        (let
          [j : i64 0]
          (while (< j 1)
            (set! s (+ s a))
            (set! j (+ j 1))))
        (set! k (+ k 1)))
      (let
        [w : i64 (+ s (+ b (+ bias (cast scale : i64))))]
        (set! (array-ref out idx) w)
        (set! st.total (+ st.total w))
        w))))

(define (run-loop-pack
  [xs : (& (Slice i64))]
  [ys : (& (Slice i64))]
  [out : (&mut (Slice i64))]
  [st : (&mut PackAccState)]
  [bias : i64]
  [scale : f64]
  [n : i64]) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    (while (< i n)
      (set! acc (+ acc (loop-worker xs ys out st bias scale i (% i 2))))
      (set! i (+ i 1)))
    (when
      (> n 100)
      (set! acc (+ acc (loop-worker xs ys out st bias scale 0 1)))
      (set! acc (+ acc (loop-worker xs ys out st bias scale 1 1)))
      (set! acc (+ acc (loop-worker xs ys out st bias scale 2 1))))
    acc))

;; (b) Self-recursive >6-word callee with phi-return tail recursion on its
;; final branch plus a non-tail recursive call inside a loop.
(define (tree-scan
  [a : (& (Slice i64))]
  [b : (& (Slice i64))]
  [c : (& (Slice i64))]
  [lo : i64]
  [hi : i64]
  [depth : i64]
  [acc : i64]) : i64
  (let
    [h : i64 (+ acc (+ (array-ref a depth) (+ (array-ref b depth) lo)))]
    [k : i64 0]
    (while (< k 1)
      (when (> depth 1) (set! h (tree-scan a b c lo hi (- depth 2) h)))
      (set! k (+ k 1)))
    (when
      (> depth 0)
      (set! h (tree-scan a b c lo hi (- depth 1) (+ h (array-ref c depth) hi))))
    h))

;; (c) Mutually-recursive >6-word SCC forwarding invariant slices + scalars
;; across both Call and TailCall edges.
(define (mutual-even
  [a : (& (Slice i64))]
  [b : (& (Slice i64))]
  [c : (& (Slice i64))]
  [bias : i64]
  [n : i64]
  [acc : i64]) : i64
  (if (<= n 0)
    (+ acc bias)
    (let
      [mid : i64 (mutual-odd a b c bias (- n 1) (+ acc (array-ref a (% n 4))))]
      (if (> n 2)
        (mutual-odd a b c bias (- n 2) (+ mid (array-ref b (% n 4))))
        mid))))

(define (mutual-odd
  [a : (& (Slice i64))]
  [b : (& (Slice i64))]
  [c : (& (Slice i64))]
  [bias : i64]
  [n : i64]
  [acc : i64]) : i64
  (if (<= n 0)
    acc
    (mutual-even a b c bias (- n 1) (+ acc (array-ref c (% n 4))))))

(define (main) : i64
  (let
    [seed : i64 (io.arg-count)]
    [xs : (Array i64 4) (array (+ seed 1) 2 3 4)]
    [ys : (Array i64 4) (array 10 20 30 40)]
    [zs : (Array i64 4) (array 5 6 7 8)]
    [out : (Array i64 4) (array 0 0 0 0)]
    [st : PackAccState (PackAccState 0 0)]
    [r1 : i64
      (run-loop-pack
        (& xs)
        (& ys)
        (&mut out)
        (&mut st)
        (+ seed 6)
        (cast (+ seed 1) : f64)
        4)]
    [r2 : i64 (tree-scan (& xs) (& ys) (& zs) 3 5 3 0)]
    [r3 : i64 (mutual-even (& xs) (& ys) (& zs) 11 4 0)]
    ;; Expected for seed == 1 (1 argv entry):
    ;; xs = [2, 2, 3, 4], ys = [10, 20, 30, 40], zs = [5, 6, 7, 8]
    ;; bias = seed+6 = 7, scale = seed+1 = 2.0
    ;; r1: i=0 (mode 0): 2+7=9 (hits=1)
    ;;     i=1 (mode 1): 2*3+20+7+2=35 (out[1]=35, total=35)
    ;;     i=2 (mode 0): 3+7=10 (hits=2)
    ;;     i=3 (mode 1): 4*3+40+7+2=61 (out[3]=61, total=96)
    ;;     r1 = 115, st.total = 96, st.hits = 2, out[1]+out[3] = 96
    ;;     (in general r1 = 108 + 7*seed, st.total = 92 + 4*seed)
    ;; r2: tree-scan(depth=0, acc) = acc + 2 + 10 + 3 = acc + 15
    ;;     tree-scan(depth=1, acc) = tree-scan(0, (acc+2+20+3)+6+5) = acc + 51
    ;;     tree-scan(depth=2, acc) = h0=acc+3+30+3=acc+36; loop: tree-scan(0,h0)=acc+51;
    ;;       tail: tree-scan(1, acc+51+7+5)=acc+51+12+51=acc+114
    ;;     tree-scan(depth=3, acc) = h0=acc+4+40+3=acc+47; loop: tree-scan(1,h0)=acc+98;
    ;;       tail: tree-scan(2, acc+98+8+5)=acc+98+13+114=acc+225
    ;; r3: mutual-odd(0,a)=a; mutual-even(0,a)=a+11
    ;;     mutual-odd(1,a)=mutual-even(0,a+6)=a+17
    ;;     mutual-even(1,a)=mutual-odd(0,a+2)=a+2
    ;;     mutual-odd(2,a)=mutual-even(1,a+7)=a+9
    ;;     mutual-even(2,a)=mutual-odd(1,a+3)=a+20
    ;;     mutual-odd(3,a)=mutual-even(2,a+8)=a+28
    ;;     mutual-even(3,a): mid=mutual-odd(2,a+4)=a+13; tail=mutual-odd(1,a+13+40)=a+70
    ;;     mutual-odd(4,a)=mutual-even(3,a+5)=a+75
    ;;     mutual-even(4,0): mid=mutual-odd(3,2)=30; tail=mutual-odd(2,30+10)=49
    (if (and
      (= r1 (+ 108 (* seed 7)))
      (= st.total (+ 92 (* seed 4)))
      (= st.hits 2)
      (= (+ (array-ref out 1) (array-ref out 3)) st.total)
      (= r2 (+ 222 (* seed 3)))
      (= r3 (+ 48 seed)))
      42
      1)))