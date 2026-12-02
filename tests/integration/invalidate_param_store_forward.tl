;; #9494: an `:invalidate` arena parameter stored in a constructor, or
;; forwarded inside a `with` scope, is the arena itself: `build` types it as
;; `check` does, without the parameter's `:invalidate` wrapper.
(import stdlib.arena)
(import stdlib.string)

(defstruct Store
  (:lifetimes o q)
  (arena (arena.Arena o))
  (val (& q i64)))

(define (consume [st : (Store r q) (:invalidate r)]) : i64
  (let
    [v : i64 (deref st.val)]
    (begin
      (arena.destroy-safe! st.arena)
      v)))

(define (wrap [a : (arena.Arena r) (:invalidate r)] [x : (& q i64)]) : i64
  (consume (Store a x)))

(define (drop-text [text : String]) : unit
  (let
    [_ : i64 (string.string-length (& text))]
    unit))

(defstruct TextOwner
  (:cleanup cleanup-text-owner)
  (text String (:cleanup drop-text)))

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

(define (forward [a : (arena.Arena s) (:invalidate s)]) : i64
  (let
    [o (arena.make)]
    [n : i64
      (with
        ([w
            (in-arena o (TextOwner (string.append "owner" "-text")))
            cleanup-text-owner])
        (begin
          (release a)
          (if (string.string=? (& w.text) "owner-text")
            2
            7)))]
    (begin
      (release o)
      n)))

(define (main) : i64
  (let
    [local : i64 40]
    (+ (wrap (arena.make) (& local)) (forward (arena.make)))))