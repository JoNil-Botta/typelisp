;; #9262: an arena cannot be destroyed after a lambda in lifetime-parameterized structs and enums
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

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
    [owner (arena.make-atomic)]
    (let
      [f
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (string-length text)))))]
      [w (Wrap f)]
      [e (EWrap.Mk f)]
      (run-ref (& w))
      (run-enum (& e))
      (run-box (box (Wrap f)))
      (run-plain w)
      (arena.destroy-safe! owner)
      42)))