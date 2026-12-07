;; SPMD tail lanes, narrow wraps and casts agree with scalar code.
(define (tail-sum) : i64
  (let
    [xs : (__tl_dyn-array i64) (__tl_make-array i64 11)]
    (foreach ([i : i64 0 11]) (set! (array-ref xs i) (+ i 1)))
    (spmd-reduce sum ([i : i64 0 11]) 0 (array-ref xs i))))

(define (u32-wrap) : bool
  (let
    [w : (__tl_dyn-array u32) (__tl_make-array u32 9)]
    (foreach
      ([i : i64 0 9])
      (set! (array-ref w i) (+ (cast 4294967290 : u32) (cast i : u32))))
    (= (array-ref w 8) (cast 2 : u32))))

(define (signed-shr) : bool
  (let
    [sr : (__tl_dyn-array i32) (__tl_make-array i32 9)]
    (foreach
      ([i : i64 0 9])
      (set! (array-ref sr i) (shr (cast -64 : i32) (cast i : i32))))
    (and
      (= (array-ref sr 8) (cast -1 : i32))
      (= (array-ref sr 3) (cast -8 : i32)))))

(define (i8-wrap) : bool
  (let
    [m : (__tl_dyn-array i8) (__tl_make-array i8 9)]
    (foreach
      ([i : i64 0 9])
      (set! (array-ref m i) (* (cast 100 : i8) (cast i : i8))))
    (= (array-ref m 3) (cast 44 : i8))))

(define (u16-narrow) : bool
  (let
    [nc : (__tl_dyn-array i64) (__tl_make-array i64 9)]
    (foreach
      ([i : i64 0 9])
      (set! (array-ref nc i) (cast (cast (+ i 65530) : u16) : i64)))
    (= (array-ref nc 8) 2)))

(define (tail-stays-in-view) : bool
  (let
    [tail : (__tl_dyn-array i64) (__tl_make-array i64 13)]
    (set! (array-ref tail 12) 42)
    (let
      [v (slice-mut-view tail 0 12)]
      (foreach ([i : i64 0 12]) (set! (array-ref v i) 7)))
    (and (= (array-ref tail 12) 42) (= (array-ref tail 11) 7))))

(define (main) : i64
  (cond
    [(!= (tail-sum) 66) 1]
    [(not (u32-wrap)) 2]
    [(not (signed-shr)) 3]
    [(not (i8-wrap)) 4]
    [(not (u16-narrow)) 5]
    [(not (tail-stays-in-view)) 6]
    [else 0]))