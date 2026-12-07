(cfg
  (any
    template-resource
    template-resource-module
    template-resource-splice
    template-resource-body
    template-in-arena
    template-with-arena
    template-with-scratch
    template-with-escape
    template-while
    template-comptime
    template-lambda
    template-foreach
    template-foreach-two
    template-foreach-active
    template-lane-value
    template-reduce
    template-scan
    template-compact
    template-foreach-capture
    template-with-arena-capture
    template-broadcast)
  (import fixture.src.lib as fixture))
(cfg (any template-in-arena template-with-escape) (import stdlib.arena))

(define released : i64
  0)

(define (release [value : i64]) : unit
  (set! released value))

(cfg
  template-resource
  (define (main) : i64
    (let
      [held : i64 40]
      [actual : i64 (fixture.resource 2 held release)]
      (if (= released 2)
        actual
        1))))

(cfg template-resource-module (import (fixture.resource-module) as generated))

(cfg
  template-resource-module
  (define (main) : i64
    (generated.answer 41)))

(cfg
  template-resource-splice
  (define (main) : i64
    (fixture.resource-splice release 0 42)))

(cfg
  template-resource-body
  (define (main) : i64
    (+ 40 (fixture.resource-body release))))

(cfg template-in-arena (fixture.in-arena-decls))

(cfg
  template-in-arena
  (define (main) : i64
    (arena-answer (arena.current) 41)))

(cfg
  template-with-arena
  (define (main) : i64
    (fixture.with-arena-value 42)))

(cfg
  template-with-scratch
  (define (main) : i64
    (fixture.with-scratch-value 42)))

(cfg
  template-with-escape
  (define (main) : i64
    (fixture.with-escape-value (arena.current) 42)))

(cfg
  template-while
  (define (main) : i64
    (+ 33 (fixture.while-value 5))))

(cfg
  template-comptime
  (define (main) : i64
    (fixture.comptime-value 41)))

(cfg
  template-lambda
  (define (main) : i64
    (let
      [x : i64 40]
      (fixture.lambda-value x))))

(cfg
  template-foreach
  (define (main) : i64
    (let
      [out : (Array i64 3) (make-array i64 3)]
      (fixture.foreach-value out 3)
      (+ 40 (array-ref out 2)))))

(cfg
  template-foreach-two
  (define (main) : i64
    (let
      [out : (Array i64 6) (make-array i64 6)]
      (fixture.foreach-two out)
      (+ 37 (array-ref out 5)))))

(cfg
  template-foreach-active
  (define (main) : i64
    (let
      [total : i64 0]
      (fixture.active-value (set! total (+ total 1)))
      (+ 39 total))))

(cfg
  template-lane-value
  (define (main) : i64
    (let
      [total : i64 0]
      (fixture.lane total)
      (+ 39 total))))

(cfg
  template-reduce
  (define (main) : i64
    (+ 39 (fixture.reduce-value 3))))

(cfg
  template-scan
  (define (main) : i64
    (let
      [out : (Array i64 3) (make-array i64 3)]
      (fixture.scan-value out)
      (+ 36 (array-ref out 2)))))

(cfg
  template-compact
  (define (main) : i64
    (let
      [out : (Array i64 2) (make-array i64 2)]
      (fixture.compact-value out)
      (+ 39 (array-ref out 1)))))

(cfg
  template-foreach-capture
  (define (main) : i64
    (let
      [i : i64 14]
      [out : (Array i64 3) (make-array i64 3)]
      (fixture.foreach-capture out i)
      (+ (array-ref out 0) (array-ref out 1) (array-ref out 2)))))

(cfg
  template-with-arena-capture
  (define (main) : i64
    (let
      [r : i64 40]
      (fixture.with-arena-capture r))))

(cfg
  template-broadcast
  (define (main) : i64
    (let
      [xs : (__tl_dyn-array i64) (__tl_make-array i64 4)]
      [out : (__tl_dyn-array i64) (__tl_make-array i64 4)]
      (set! (array-ref xs 0) 21)
      (fixture.broadcast-value out xs)
      (array-ref out 0))))