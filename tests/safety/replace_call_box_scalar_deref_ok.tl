;; #9051: storage-backed scalar dereference through a &mut-returning call works
;; in replace! and updates the original boxed storage.
(define (locate [value : (&mut value i64)]) : (&mut value i64)
  value)

(define (main) : i64
  (let
    [bx : (Box i64) (box 41)]
    [old (replace! (deref (locate (&mut (deref bx)))) 42)]
    (if (and (= old 41) (= (deref bx) 42))
      42
      1)))