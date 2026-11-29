;; Call lifetime inference is independent of argument order (#9087): a
;; consumer of a shorter lifetime with an invariant occurrence, an invariant
;; result fixed by its expected type, and incomparable upper bounds met by a
;; lower bound all pass in either order.
(import stdlib.string)

(defstruct RefBox
  (:lifetimes t)
  (value (& t i64)))

(defstruct Consumer
  (:lifetimes t)
  (apply (-> (& t i64) i64)))

(defstruct Both
  (:lifetimes t)
  (get (-> (& t i64) (& t i64))))

(defstruct StrBox
  (:lifetimes t)
  (value (& t str)))

(define (take [consumer : (Consumer t)] [target : (&mut r (RefBox t))]) : i64
  (consumer.apply target.value))

(define (take-swapped [target : (&mut r (RefBox t))] [consumer : (Consumer t)]) : i64
  (consumer.apply target.value))

(define (keep [v : (& t i64)]) : (& t i64)
  v)

(define (both [_x : (& t i64)] [_consumer : (Consumer t)]) : (Both t)
  (Both keep))

(define (both-swapped [_consumer : (Consumer t)] [_x : (& t i64)]) : (Both t)
  (Both keep))

(define (feed [x : (& t i64)] [y : (& t i64)] [consumer : (Consumer t)]) : i64
  (+ (consumer.apply x) (consumer.apply y)))

(define (feed-first [consumer : (Consumer t)] [x : (& t i64)] [y : (& t i64)]) : i64
  (+ (consumer.apply x) (consumer.apply y)))

;; Repeated mixed constraints: the formal meets a lower bound, an invariant
;; pin and an upper bound twice each.
(define (mixed
  [x : (& t i64)]
  [first : (Consumer t)]
  [target : (&mut r (RefBox t))]
  [second : (Consumer t)]
  [y : (& t i64)]) : i64
  (+ (first.apply x) (second.apply y) (first.apply target.value)))

(define (probe-take [target : (&mut r (RefBox a))] [swapped? : bool]) : i64
  (let
    [local : i64 1]
    [callback : (-> (& local i64) i64)
      (lambda ([value : (& local i64)]) : i64
        (deref value))]
    [consumer : (Consumer local) (Consumer callback)]
    (if swapped?
      (take-swapped target consumer)
      (take consumer target))))

;; The #9087 reproducer's exact shape, in both orders.
(define (probe-issue [target : (&mut a (RefBox a))] [swapped? : bool]) : i64
  (let
    [local : i64 7]
    [callback : (-> (& local i64) i64)
      (lambda ([value : (& local i64)]) : i64
        (deref value))]
    [consumer : (Consumer local) (Consumer callback)]
    (if swapped?
      (take-swapped target consumer)
      (take consumer target))))

(define (probe-both [x : (& a i64)]) : i64
  (let
    [local : i64 1]
    [callback : (-> (& local i64) i64)
      (lambda ([v : (& local i64)]) : i64
        (deref v))]
    [consumer : (Consumer local) (Consumer callback)]
    [first : (Both a) (both x consumer)]
    [second : (Both a) (both-swapped consumer x)]
    (+ (deref (first.get x)) (deref (second.get x)))))

(define (probe-feed [x : (& a i64)] [y : (& b i64)]) : i64
  (let
    [local : i64 1]
    [callback : (-> (& local i64) i64)
      (lambda ([v : (& local i64)]) : i64
        (deref v))]
    [consumer : (Consumer local) (Consumer callback)]
    (+ (feed x y consumer) (feed-first consumer x y))))

(define (probe-mixed [x : (& a i64)] [target : (&mut r (RefBox a))]) : i64
  (let
    [local : i64 1]
    [callback : (-> (& local i64) i64)
      (lambda ([v : (& local i64)]) : i64
        (deref v))]
    [consumer : (Consumer local) (Consumer callback)]
    ;; The call sits inside another call's argument list.
    (+ 3 (mixed x consumer target consumer x))))

;; A string literal is static, so it may be stored under a pinned lifetime in
;; either order, and a String temporary may be used within its own call.
(define (put [v : (& t str)] [target : (&mut r (StrBox t))]) : unit
  (set! target.value v))

(define (put-swapped [target : (&mut r (StrBox t))] [v : (& t str)]) : unit
  (set! target.value v))

(define (pick-str [_x : (& t str)] [y : (& t str)]) : (& t str)
  y)

(define (mk) : String
  "temporary")

(define (probe-literal [target : (&mut r (StrBox a))]) : i64
  (put "ab" target)
  (put-swapped target "abc")
  (+ (string-length target.value) (string-length (pick-str (mk) (mk)))))

(define (main) : i64
  (let
    [two : i64 2]
    [three : i64 3]
    [box : (RefBox three) (RefBox (& three))]
    [take-sum : i64
      (+ (probe-take (&mut box) false) (probe-take (&mut box) true))]
    [mixed-sum : i64 (probe-mixed (& two) (&mut box))]
    [held : String "held"]
    [text : (StrBox held) (StrBox (& held))]
    ;; 6 + 4 + 10 + 10 + 3 + 9 = 42
    (if (=
      (+
        take-sum
        (probe-both (& two))
        (probe-feed (& two) (& three))
        mixed-sum
        (probe-literal (&mut text)))
      42)
      42
      1)))