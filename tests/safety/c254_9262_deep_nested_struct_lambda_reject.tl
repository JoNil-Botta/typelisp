;; #9262: passing a 17-deep nested struct `(& s15)` wrapping `S0..S15` where `S0`
;; holds `(-> (in r ti.SpawnResult))` exceeds the depth-16 traversal bound and
;; must fail closed by marking active atomic owner `g-owner` unjoined so
;; `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(defstruct S0
  (:lifetimes r)
  (f (-> (in r ti.SpawnResult))))

(defstruct S1
  (:lifetimes r)
  (x (S0 r)))

(defstruct S2
  (:lifetimes r)
  (x (S1 r)))

(defstruct S3
  (:lifetimes r)
  (x (S2 r)))

(defstruct S4
  (:lifetimes r)
  (x (S3 r)))

(defstruct S5
  (:lifetimes r)
  (x (S4 r)))

(defstruct S6
  (:lifetimes r)
  (x (S5 r)))

(defstruct S7
  (:lifetimes r)
  (x (S6 r)))

(defstruct S8
  (:lifetimes r)
  (x (S7 r)))

(defstruct S9
  (:lifetimes r)
  (x (S8 r)))

(defstruct S10
  (:lifetimes r)
  (x (S9 r)))

(defstruct S11
  (:lifetimes r)
  (x (S10 r)))

(defstruct S12
  (:lifetimes r)
  (x (S11 r)))

(defstruct S13
  (:lifetimes r)
  (x (S12 r)))

(defstruct S14
  (:lifetimes r)
  (x (S13 r)))

(defstruct S15
  (:lifetimes r)
  (x (S14 r)))

(define (run-deep [s : (& a (S15 r))]) : unit
  (let
    [_ (s.x.x.x.x.x.x.x.x.x.x.x.x.x.x.x.f)]
    unit))

(define (main) : i64
  (let
    [f
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [s15
      (S15
        (S14
          (S13
            (S12
              (S11 (S10 (S9 (S8 (S7 (S6 (S5 (S4 (S3 (S2 (S1 (S0 f))))))))))))))))]
    (run-deep (& s15))
    (with-escape g-owner (in-arena g-owner 42))))