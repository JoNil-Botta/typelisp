;; #8890: positive controls for self-named nominal carriers: carried references,
;; reborrows through carried references, and written annotations keep caller `a`.
(defstruct Holder
  (:lifetimes a)
  (val i64)
  (r (& a i64))
  (cb (-> (& a i64) unit)))

(define (pass-carried-param [a : (Holder a)]) : (& a i64)
  (let
    [sink a.cb]
    [p : (& a i64) a.r]
    [q : (& a i64) (& a.r)]
    (sink p)
    (sink q)
    (& a a.r)))

(define (store-carried-local [h : (Holder a)] [slot : (&mut s (& a i64))]) : i64
  (let
    [a : (Holder a) h]
    [p : (& a i64) a.r]
    (set! (deref slot) p)
    (set! (deref slot) (& a.r))
    (let
      [local-ref (& a.val)]
      (+ (deref local-ref) (deref (deref slot))))))

(define (main) : i64
  0)