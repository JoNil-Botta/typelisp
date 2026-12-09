;; #10946: forged public fields of Map and Set (-1, 0 and a huge value, on a
;; default and on a populated table) give wrong-but-defined results: every
;; insert, lookup, remove, grow, iteration and entry operation stays in bounds
;; and terminates.
(import stdlib.hashmap)
(import stdlib.set)
(import (hashmap.hashmap i64 i64) as imap)
(import (hashmap.hashmap String i64) as smap)
(import (set.set i64) as iset)
(import (set.set String) as sset)

(define (forged-value [which : i64]) : i64
  (match which
    [0 -1]
    [1 0]
    [_ 1099511627776]))

(define (skey [index : i64]) : String
  (match index
    [0 "k0"]
    [1 "k1"]
    [2 "k2"]
    [3 "k3"]
    [4 "k4"]
    [5 "k5"]
    [6 "k6"]
    [_ "k7"]))

(define (exercise-imap [m : (&mut m imap.Map)]) : i64
  (let
    [acc : i64 0]
    (imap.insert-ref! m 1 10)
    (imap.insert-ref! m 2 20)
    (imap.insert-if-absent-ref! m 3 30)
    (imap.insert-or-update-ref! m 1 11)
    (imap.insert-ref! m 9 90)
    (set! acc (+ acc (imap.get-value-or (& m) 1 0)))
    (when (imap.contains? (& m) 2) (set! acc (+ acc 1)))
    (imap.remove-ref! m 2)
    (imap.remove-ref! m 99)
    (imap.entry-or-insert-ref! m 4 40)
    (imap.mut-entry-set! (imap.get-mut-entry m 1) 12)
    (imap.mut-entry-set! (imap.get-mut-entry m 77) 1)
    (set! acc (+ acc (imap.mut-entry-value-or (& (imap.get-mut-entry m 4)) 0)))
    (imap.grow! m)
    (imap.insert-ref! m 5 50)
    ;; A hand-built entry: absent at a wild index, or present at an in-range one.
    (imap.mut-entry-set! (imap.MutEntry (&mut m.slots) 1000 false 1 0) 1)
    (imap.mut-entry-set! (imap.MutEntry (&mut m.slots) 0 true 1 0) 2)
    (let
      [index : i64 (imap.next-occupied (& m) 0)]
      (while (< index (imap.capacity (& m)))
        (set! acc (+ acc (imap.entry-value-or (imap.entry-at (& m) index) 0)))
        (set! index (imap.next-occupied (& m) (+ index 1)))))
    (let
      [copy : imap.Map (imap.clone-map (& m))]
      (imap.insert-ref! (&mut copy) 6 60)
      (set! acc (+ acc (imap.get-value-or (& copy) 6 0))))
    (set! acc (+ acc (imap.len (& m)) (imap.deleted (& m))))
    (imap.clear-ref! m)
    (imap.insert-ref! m 7 70)
    (+ acc (imap.get-value-or (& m) 7 0))))

(define (exercise-smap [m : (&mut m smap.Map)]) : i64
  (let
    [acc : i64 0]
    (smap.insert-ref! m (skey 1) 10)
    (smap.insert-ref! m (skey 2) 20)
    (smap.insert-if-absent-ref! m (skey 3) 30)
    (smap.insert-or-update-ref! m (skey 1) 11)
    (smap.insert-ref! m (skey 0) 90)
    (set! acc (+ acc (smap.get-value-or (& m) (skey 1) 0)))
    (when (smap.contains? (& m) (skey 2)) (set! acc (+ acc 1)))
    (smap.remove-ref! m (skey 2))
    (smap.remove-ref! m (skey 7))
    (smap.entry-or-insert-ref! m (skey 4) 40)
    (smap.mut-entry-set! (smap.get-mut-entry m (skey 1)) 12)
    (smap.mut-entry-set! (smap.get-mut-entry m (skey 6)) 1)
    (smap.grow! m)
    (smap.insert-ref! m (skey 5) 50)
    (smap.mut-entry-set! (smap.MutEntry (&mut m.slots) 1000 false (skey 1) 0) 1)
    (smap.mut-entry-set! (smap.MutEntry (&mut m.slots) 0 true (skey 1) 0) 2)
    (let
      [index : i64 (smap.next-occupied (& m) 0)]
      (while (< index (smap.capacity (& m)))
        (set! acc (+ acc (smap.entry-value-or (smap.entry-at (& m) index) 0)))
        (set! index (smap.next-occupied (& m) (+ index 1)))))
    (let
      [copy : smap.Map (smap.clone-map (& m))]
      (smap.insert-ref! (&mut copy) (skey 6) 60)
      (set! acc (+ acc (smap.get-value-or (& copy) (skey 6) 0))))
    (set! acc (+ acc (smap.len (& m)) (smap.deleted (& m))))
    (smap.clear-ref! m)
    (smap.insert-ref! m (skey 7) 70)
    (+ acc (smap.get-value-or (& m) (skey 7) 0))))

(define (exercise-iset [s : (&mut s iset.Set)]) : i64
  (let
    [acc : i64 0]
    (iset.insert-ref! s 1)
    (iset.insert-ref! s 2)
    (iset.insert-ref! s 3)
    (iset.insert-ref! s 1)
    (when (iset.contains? (& s) 2) (set! acc (+ acc 1)))
    (iset.remove-ref! s 2)
    (iset.remove-ref! s 99)
    (iset.grow s)
    (iset.insert-ref! s 4)
    (iset.insert-ref! s 5)
    (let
      [index : i64 (iset.next-occupied (& s) 0)]
      (while (< index (iset.capacity (& s)))
        (set! acc (+ acc (iset.entry-key-or (iset.entry-at (& s) index) 0)))
        (set! index (iset.next-occupied (& s) (+ index 1)))))
    (+ acc (iset.len (& s)))))

(define (exercise-sset [s : (&mut s sset.Set)]) : i64
  (let
    [acc : i64 0]
    (sset.insert-ref! s (skey 1))
    (sset.insert-ref! s (skey 2))
    (sset.insert-ref! s (skey 3))
    (sset.insert-ref! s (skey 1))
    (when (sset.contains? (& s) (skey 2)) (set! acc (+ acc 1)))
    (sset.remove-ref! s (skey 2))
    (sset.remove-ref! s (skey 7))
    (sset.grow s)
    (sset.insert-ref! s (skey 4))
    (sset.insert-ref! s (skey 5))
    (let
      [index : i64 (sset.next-occupied (& s) 0)]
      (while (< index (sset.capacity (& s)))
        (match (sset.entry-at (& s) index)
          [(sset.Entry.Some _) (set! acc (+ acc 1))]
          [_ unit])
        (set! index (sset.next-occupied (& s) (+ index 1)))))
    (+ acc (sset.len (& s)))))

;; `field` 0 forges len and 1 the growth limit; a populated table also holds a
;; tombstone and, with a large forged limit, fills up without growing.
(define (imap-case [populated : bool] [field : i64] [value : i64]) : i64
  (let
    [ms : (Array imap.Map 1) (make-array imap.Map 1)]
    (if populated
      (begin
        (set! (array-ref ms 0) (imap.new))
        (imap.insert-ref! (&mut (array-ref ms 0)) 20 1)
        (imap.insert-ref! (&mut (array-ref ms 0)) 21 1)
        (let
          [_removed (imap.remove-ref! (&mut (array-ref ms 0)) 20)]
          unit))
      unit)
    (if (= field 0)
      (set! (array-ref ms 0).len value)
      (set! (array-ref ms 0).growth-limit value))
    (exercise-imap (&mut (array-ref ms 0)))))

(define (smap-case [populated : bool] [field : i64] [value : i64]) : i64
  (let
    [ms : (Array smap.Map 1) (make-array smap.Map 1)]
    (if populated
      (begin
        (set! (array-ref ms 0) (smap.new))
        (smap.insert-ref! (&mut (array-ref ms 0)) (skey 3) 1)
        (smap.insert-ref! (&mut (array-ref ms 0)) (skey 6) 1)
        (let
          [_removed (smap.remove-ref! (&mut (array-ref ms 0)) (skey 3))]
          unit))
      unit)
    (if (= field 0)
      (set! (array-ref ms 0).len value)
      (set! (array-ref ms 0).growth-limit value))
    (exercise-smap (&mut (array-ref ms 0)))))

;; `field` 0 forges len and 1 the deleted count.
(define (iset-case [populated : bool] [field : i64] [value : i64]) : i64
  (let
    [ss : (Array iset.Set 1) (make-array iset.Set 1)]
    (if populated
      (begin
        (set! (array-ref ss 0) (iset.with-capacity 4))
        (iset.insert-ref! (&mut (array-ref ss 0)) 20)
        (iset.insert-ref! (&mut (array-ref ss 0)) 21)
        (let
          [_removed (iset.remove-ref! (&mut (array-ref ss 0)) 20)]
          unit))
      unit)
    (if (= field 0)
      (set! (array-ref ss 0).len value)
      (set! (array-ref ss 0).deleted value))
    (exercise-iset (&mut (array-ref ss 0)))))

(define (sset-case [populated : bool] [field : i64] [value : i64]) : i64
  (let
    [ss : (Array sset.Set 1) (make-array sset.Set 1)]
    (if populated
      (begin
        (set! (array-ref ss 0) (sset.with-capacity 4))
        (sset.insert-ref! (&mut (array-ref ss 0)) (skey 3))
        (sset.insert-ref! (&mut (array-ref ss 0)) (skey 6))
        (let
          [_removed (sset.remove-ref! (&mut (array-ref ss 0)) (skey 3))]
          unit))
      unit)
    (if (= field 0)
      (set! (array-ref ss 0).len value)
      (set! (array-ref ss 0).deleted value))
    (exercise-sset (&mut (array-ref ss 0)))))

;; `slots` is public too: an odd-length table whose forged stored hashes all
;; collide must still rehash into Empty slots when it grows.
(define (forged-slots-case) : i64
  (let
    [m : smap.Map (smap.new)]
    [i : imap.Map (imap.new)]
    (set! m.slots (__tl_make-array smap.GeneratedHashmapSlot 3))
    (set!
      (array-ref m.slots 0)
      (smap.GeneratedHashmapSlot
        (smap.GeneratedHashmapSlotState.Occupied)
        "a"
        1
        0))
    (set!
      (array-ref m.slots 1)
      (smap.GeneratedHashmapSlot
        (smap.GeneratedHashmapSlotState.Occupied)
        "b"
        2
        0))
    (set!
      (array-ref m.slots 2)
      (smap.GeneratedHashmapSlot
        (smap.GeneratedHashmapSlotState.Occupied)
        "c"
        3
        0))
    (smap.grow! (&mut m))
    (set! i.slots (__tl_make-array imap.GeneratedHashmapSlot 7))
    (set! i.growth-limit 1099511627776)
    (let
      [k : i64 0]
      (while (< k 40)
        (imap.insert-ref! (&mut i) k k)
        (set! k (+ k 1))))
    (imap.grow! (&mut i))
    (+ (exercise-smap (&mut m)) (exercise-imap (&mut i)))))

(define (main) : i64
  (let
    [acc : i64 0]
    [cases : i64 0]
    [round : i64 0]
    (while (< round 12)
      (let
        [populated : bool (>= round 6)]
        [field : i64 (bit-and (shr round 1) 1)]
        [value : i64 (forged-value (- round (* (/ round 3) 3)))]
        (set!
          acc
          (+
            acc
            (imap-case populated field value)
            (smap-case populated field value)
            (iset-case populated field value)
            (sset-case populated field value)))
        (set! cases (+ cases 1)))
      (set! round (+ round 1)))
    (set! acc (+ acc (forged-slots-case)))
    (if (= cases 12)
      42
      (+ 1 (bit-and acc 0)))))