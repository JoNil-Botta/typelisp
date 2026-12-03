;; `try` on a temporary takes its shell over in both arms: the success
;; payload's binder owns it, and the error path owes nothing.
(define cleaned : i64
  0)

(define (release [n : i64]) : unit
  (set! cleaned (+ cleaned n)))

(defstruct Owner
  (:cleanup close-owner)
  (n i64 (:cleanup release)))

(defenum OwnerResult
  (:cleanup close-owner-result)
  (OkOwner Owner (:owned))
  (ErrOwner i64))

(define (make [fail? : bool]) : OwnerResult
  (if fail?
    (ErrOwner 7)
    (OkOwner (Owner 20))))

(define (take [fail? : bool]) : OwnerResult
  (let
    [owner : Owner (try (make fail?))]
    (OkOwner owner)))

(define (main) : i64
  (+
    (match (take false)
      [(OkOwner owner)
        (close-owner owner)
        cleaned]
      [(ErrOwner code) code])
    (match (take true)
      [(OkOwner owner)
        (close-owner owner)
        100]
      [(ErrOwner code) code])
    15))