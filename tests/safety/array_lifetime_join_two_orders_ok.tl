;; An inferred array literal joins a caller reference with a local one at the
;; local's shorter lifetime, in either order (#9089).
(define (caller-first [xs : (& a (Array i64 2))]) : i64
  (let
    [z : i64 7]
    [refs (array (& (array-ref xs 0)) (& z))]
    (+ (deref (array-ref refs 0)) (deref (array-ref refs 1)))))

(define (local-first [xs : (& a (Array i64 2))]) : i64
  (let
    [z : i64 7]
    [refs (array (& z) (& (array-ref xs 0)))]
    (+ (deref (array-ref refs 0)) (deref (array-ref refs 1)))))

(define (main) : i64
  (let
    [xs : (Array i64 2) (array 5 6)]
    (+ (caller-first (& xs)) (* 2 (local-first (& xs))))))