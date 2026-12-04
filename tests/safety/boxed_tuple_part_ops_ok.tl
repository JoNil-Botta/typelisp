;; #10486: box contents parts are places of their own: a Copy part is stored,
;; another part is borrowed and read, and then the box is matched apart once
;; that borrow is dead (exit 42).
(define (g) : i32
  (let
    [b (box (tuple (box 40) 1))]
    (set! (tuple-ref (deref b) 1) 2)
    (let
      [p (& (tuple-ref (deref b) 0))]
      [n (deref (deref p))]
      (match b
        [(box (tuple c k)) (+ (- (deref c) n) (+ 40 k))]))))

(define (main) : i32
  (g))