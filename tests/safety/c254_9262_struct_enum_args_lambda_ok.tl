;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; workers started through lifetime-parameterized structs and enums.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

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
  (begin
    (tl_arena_poison_enable)
    (let
      [f
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena g-owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (let
                  [_ (time.sleep-ms 60)]
                  [n : i64
                    (if (string.eq text "owned-text")
                      10
                      (io.panic "the worker lost a value of the arena"))]
                  n)))))]
      [w (Wrap f)]
      [e (EWrap.Mk f)]
      (run-ref (& w))
      (run-enum (& e))
      (run-box (box (Wrap f)))
      (run-plain w)
      (let
        [n : i64
          (with-escape
            g-owner
            (let
              [_ (time.sleep-ms 40)]
              (in-arena g-owner 42)))]
        [_ (time.sleep-ms 80)]
        n))))