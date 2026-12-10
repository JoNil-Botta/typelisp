;; #9262: passing lifetime-parameterized `StructArgs` (`Wrap`) or `EnumArgs`
;; (`EWrap`) holding a lambda returning `(in r ti.SpawnResult)` by value, `&`,
;; or `Box` to a helper must substitute `r -> owner`, mark `g-owner` unjoined,
;; and reject `with-escape g-owner` with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(defstruct Wrap
  (:lifetimes r)
  (f (-> (in r ti.SpawnResult))))

(defenum EWrap
  (:lifetimes r)
  (Mk (-> (in r ti.SpawnResult))))

(define (run-plain [w : (Wrap r)]) : unit
  (let
    [_ (w.f)]
    unit))

(define (run-ref [w : (& a (Wrap r))]) : unit
  (let
    [_ (w.f)]
    unit))

(define (run-box [b : (Box (Wrap r))]) : unit
  (let
    [w (deref b)]
    [_ (w.f)]
    unit))

(define (run-enum [e : (& a (EWrap r))]) : unit
  (match e
    [(EWrap.Mk f)
      (let
        [_ (f)]
        unit)]))

(define (main) : i64
  (let
    [f
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [w (Wrap f)]
    [e (EWrap.Mk f)]
    (run-ref (& w))
    (run-enum (& e))
    (run-box (box (Wrap f)))
    (run-plain w)
    (with-escape g-owner (in-arena g-owner 42))))