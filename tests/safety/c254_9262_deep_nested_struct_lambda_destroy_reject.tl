;; #9262: an arena cannot be destroyed after a lambda in a 17-deep nested struct
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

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
    [owner (arena.make-atomic)]
    (let
      [f
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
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
      (arena.destroy-safe! owner)
      42)))