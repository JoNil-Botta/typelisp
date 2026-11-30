;; #9090: twin of callable_binder_alpha_reversed_order. The callback comes
;; first; the `&mut` slot fixes `k` to `long` invariantly, so the store
;; through the instantiated callback cannot take the short reference.
(defstruct Slot
  (:lifetimes k)
  (v (& k i64)))

(define (put-rev
  [cb : (-> (&mut m (Slot k)) (& k i64) unit)]
  [slot : (&mut m (Slot k))]
  [v : (& k i64)]) : unit
  (cb slot v))

(define (store-it [s : (&mut q (Slot a))] [v : (& a i64)]) : unit
  (set! s.v v))

(define (main) : i64
  (let
    [long : i64 1]
    [held : (Slot long) (Slot (& long))]
    (let
      [short : i64 5]
      (put-rev store-it (&mut held) (& short)))
    (deref held.v)))