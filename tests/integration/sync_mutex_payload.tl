(import stdlib.sync)
(import stdlib.arena)
(import stdlib.string)

(defstruct Reading
  (small u8)
  (count i64)
  (total i64))

(defenum Status
  (Waiting)
  (Ready i64 i64))

(import (sync.mutex Reading) as reading)
(import (sync.mutex Status) as status)
(import (sync.mutex (Array i64 3)) as fixed)
(import (sync.mutex String) as text)
(import (sync.mutex u8) as byte)

(define (reading-ok?) : bool
  (match (reading.create (Reading (cast 1 : u8) 2 3))
    [(CreateErr _) false]
    [(CreateOk mutex-owned)
      (with
        ([mutex mutex-owned reading.release])
        (let
          [ok : bool
            (with
              ([guard (reading.lock (& mutex)) reading.unlock])
              (let
                [a : Reading
                  (reading.replace! guard (Reading (cast 4 : u8) 5 6))]
                [b : Reading
                  (reading.replace! guard (Reading (cast 7 : u8) 8 9))]
                (and
                  (= a.small (cast 1 : u8))
                  (= a.count 2)
                  (= a.total 3)
                  (= b.small (cast 4 : u8))
                  (= b.count 5)
                  (= b.total 6))))]
          (and (reading.close (& mutex)) ok)))]))

(define (status-ok?) : bool
  (match (status.create (Ready 19 23))
    [(CreateErr _) false]
    [(CreateOk mutex-owned)
      (with
        ([mutex mutex-owned status.release])
        (let
          [score : i64
            (with
              ([guard (status.lock (& mutex)) status.unlock])
              (match (status.replace! guard (Waiting))
                [(Ready x y) (+ x y)]
                [(Waiting) 0]))]
          (and (status.close (& mutex)) (= score 42))))]))

(define (fixed-ok?) : bool
  (match (fixed.create (array 1 2 3))
    [(CreateErr _) false]
    [(CreateOk mutex-owned)
      (with
        ([mutex mutex-owned fixed.release])
        (let
          [score : i64
            (with
              ([guard (fixed.lock (& mutex)) fixed.unlock])
              (let
                [a : (Array i64 3) (fixed.replace! guard (array 10 20 30))]
                [b : (Array i64 3) (fixed.replace! guard (array 4 5 6))]
                (+
                  (+ (array-ref a 0) (array-ref a 1))
                  (+
                    (array-ref a 2)
                    (+ (array-ref b 0) (+ (array-ref b 1) (array-ref b 2)))))))]
          (and (fixed.close (& mutex)) (= score 66))))]))

(define (text-ok?) : bool
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (text.create (in-arena owner (string.append "one" "!")))
      [(CreateErr _) false]
      [(CreateOk mutex-owned)
        (with
          ([mutex mutex-owned text.release])
          (let
            [ok : bool
              (with
                ([guard (text.lock (& mutex)) text.unlock])
                (let
                  [previous : String
                    (text.replace!
                      guard
                      (in-arena owner (string.append "two" "!")))]
                  (string.eq previous "one!")))]
            (and (text.close (& mutex)) ok)))])))

(define (main) : i64
  (if (and
    (reading-ok?)
    (status-ok?)
    (fixed-ok?)
    (text-ok?)
    (byte.create-initial-ok? (cast 9 : u8)))
    42
    1))