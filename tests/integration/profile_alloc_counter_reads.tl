(import stdlib.profile)

;; Stay on the main thread. The scoped arena is destroyed after the last
;; sample in this helper, and only scalar observations leave the scope.
(define (observe-live-allocation [total : i64] [live : i64]) : bool
  (let
    [items : (__tl_dyn-array i64) (__tl_make-array i64 4096)]
    [during-total : i64 (profile.alloc-total)]
    [during-live : i64 (profile.alloc-live)]
    [during-peak : i64 (profile.alloc-peak)]
    (set! (array-ref items 4095) 37)
    (and
      (= (array-ref items 4095) 37)
      (>= (- during-total total) 32768)
      (>= (- during-live live) 32768)
      (= during-peak during-live))))

(define (main) : i64
  (profile.alloc-reset-peak)
  (let
    [before-total : i64 (profile.alloc-total)]
    [before-live : i64 (profile.alloc-live)]
    [before-peak : i64 (profile.alloc-peak)]
    [stable-before : bool
      (and
        (= (profile.alloc-total) before-total)
        (= (profile.alloc-live) before-live)
        (= (profile.alloc-peak) before-peak))]
    [saw-allocation : bool
      (with-arena transient (observe-live-allocation before-total before-live))]
    [after-total : i64 (profile.alloc-total)]
    [after-live : i64 (profile.alloc-live)]
    [after-peak : i64 (profile.alloc-peak)]
    (if (and
      stable-before
      (= before-peak before-live)
      saw-allocation
      (>= (- after-total before-total) 32768)
      (= after-live before-live)
      (>= (- after-peak after-live) 32768)
      (= (profile.alloc-total) after-total)
      (= (profile.alloc-live) after-live)
      (= (profile.alloc-peak) after-peak))
      42
      1)))