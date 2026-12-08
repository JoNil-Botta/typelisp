(define g-flag : i64
  1)

(define (blackbox [x : i64]) : i64
  (if (= g-flag 99)
    (+ x 1)
    x))

(define (merge-dead-and-live-phis [n : i64] [k : i64]) : i64
  (let
    ;; lint-allow: unused-variable -- dead loop-header phis exercise parallel phi anchoring.
    [a : i64 0]
    ;; lint-allow: unused-variable -- dead loop-header phis exercise parallel phi anchoring.
    [b : i64 0]
    ;; lint-allow: unused-variable -- dead loop-header phis exercise parallel phi anchoring.
    [c : i64 0]
    ;; lint-allow: unused-variable -- dead loop-header phis exercise parallel phi anchoring.
    [d : i64 0]
    [live1 : i64 (blackbox (+ n 10))]
    [live2 : i64 (blackbox (+ n 20))]
    [live3 : i64 (blackbox (+ n 30))]
    [live4 : i64 (blackbox (+ n 40))]
    [i : i64 0]
    (while (< i k)
      (if (= (bit-and i 1) 0)
        (begin
          (set! a 0)
          (set! b 0)
          (set! c (+ i 1))
          (set! d (+ i 2))
          (let
            [tmp : i64 live1]
            (set! live1 live2)
            (set! live2 tmp)
            (set! live3 (+ live3 1))
            (set! live4 (+ live4 live1))))
        (begin
          (set! a (+ i 3))
          (set! b (+ i 4))
          (set! c 0)
          (set! d 0)
          (let
            [tmp : i64 live2]
            (set! live2 live1)
            (set! live1 tmp)
            (set! live3 (+ live3 2))
            (set! live4 (+ live4 live2)))))
      (set! i (+ i 1)))
    (+ (+ live1 live2) (+ live3 live4))))

(define (main) : i64
  ;; k = 6 iterations (3 even, 3 odd):
  ;; live1, live2 start at (15, 25), swap 6 times -> (15, 25)
  ;; live3 starts at 35, +1 on even (x3) and +2 on odd (x3) -> 44
  ;; live4 starts at 45:
  ;;   i=0: live1=25, live2=15 -> live4 += 25 (70)
  ;;   i=1: live1=15, live2=25 -> live4 += 25 (95)
  ;;   i=2: live1=25, live2=15 -> live4 += 25 (120)
  ;;   i=3: live1=15, live2=25 -> live4 += 25 (145)
  ;;   i=4: live1=25, live2=15 -> live4 += 25 (170)
  ;;   i=5: live1=15, live2=25 -> live4 += 25 (195)
  ;; total = 15 + 25 + 44 + 195 = 279
  (if (= (merge-dead-and-live-phis 5 6) 279)
    42
    1))