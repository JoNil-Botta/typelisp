;; #10929 positive controls inside (with-escape s ...):
;; - reading (& pre) of an (in s String) via a helper
;; - calling a non-allocating helper taking (& (arena.Arena s)) without writable storage
;; - calling a non-allocating helper mutating (&mut i64) without (& s)
;; - calling allocating branded helpers on a DIFFERENT arena (& other)
;; - cloning out (alloc-in (& s)) through (in-arena s (with-escape s ...))
(import stdlib.arena)
(import stdlib.string)

(extern (tl_arena_poison_enable) : unit)

(defstruct RefBox
  (:lifetimes m)
  (value (& m i64)))

(define (read-len [x : (& r str)]) : i64
  (string.string-length x))

(define (handle-nonzero [_a : (& (arena.Arena owner))]) : i64
  1)

(define (bump-counter [n : (&mut m i64)]) : unit
  (set! (deref n) (+ (deref n) 10)))

(define (alloc-in [a : (& (arena.Arena owner))]) : (in owner String)
  (in-arena a (string.int->string 123456789)))

(define (alloc-ref [a : (& (arena.Arena owner))]) : (& owner i64)
  (in-arena
    a
    (let
      [cell (box (ann 8 : i64))]
      (& (deref cell)))))

(define (store-in
  [a : (& (arena.Arena owner))]
  [out : (&mut owner (RefBox owner))]) : unit
  (in-arena
    a
    (let
      [cell (box (ann 18 : i64))]
      (set! out.value (& (deref cell))))))

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [s (arena.make)]
    [other (arena.make)]
    [pre (in-arena s (string.append "he" "llo"))]
    [init (in-arena other (box (ann 1 : i64)))]
    [out-other (in-arena other (RefBox (& (deref init))))]
    [other-ref : (& other i64) (& (deref init))]
    [count : i64 0]
    [sum : i64
      (with-escape
        s
        (let
          [n1 (read-len (& pre))]
          [n2 (handle-nonzero (& s))]
          [_ (bump-counter (&mut count))]
          [_ (set! other-ref (alloc-ref (& other)))]
          [_ (store-in (& other) (&mut out-other))]
          (+ n1 n2)))]
    [cloned (in-arena s (with-escape s (alloc-in (& s))))]
    [_overwrite (in-arena s (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ"))]
    (if (string.eq (& cloned) "123456789")
      (+ (+ sum count) (+ (deref out-other.value) (deref other-ref)))
      0)))