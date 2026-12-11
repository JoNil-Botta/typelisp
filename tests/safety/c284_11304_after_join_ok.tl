;; #11304 accept: direct, container, indirect fn-ptr, and closure with-escape helpers on an atomic arena succeed after join, and pre-existing allocations remain valid.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define (rewind-branded [a : (& l (arena.Arena r))]) : i64
  (with-escape (deref a) (string.string-length (string.append "aa" "bb"))))

(define (rewind-holder [h : (& a (Holder r))]) : i64
  (with-escape h.a (string.string-length (string.append "cc" "dd"))))

(define (rewind-bare [a : arena.Arena]) : i64
  (with-escape a (string.string-length (string.append "ee" "ff"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    [kept-text (in-arena owner (string.append "kept!" "-text"))]
    [f : (-> arena.Arena i64) rewind-bare]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [joined (ti.join-value-or (ti.join w) -1)]
          [n1 (rewind-branded (& owner))]
          [n3 (f owner)]
          [cl
            (lambda () : i64
              (rewind-branded (& owner)))]
          [n4 (cl)]
          [h (Holder owner)]
          [n2 (rewind-holder (& h))]
          [kept (string.string-length kept-text)]
          (if (and (= joined 10) (= kept 10) (= (+ (+ n1 n2) (+ n3 n4)) 16))
            42
            2))])))