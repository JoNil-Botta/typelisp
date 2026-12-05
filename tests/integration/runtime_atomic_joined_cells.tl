(import stdlib.runtime)
(import stdlib.thread)

;; Each participant performs 128 pairs of atomic increments. The caller
;; initializes the cell before spawn and inspects it after joining.
(define (update-i32 [address : i64]) : i64
  (unsafe
    (let
      [cell : (MutPtr i32) (int->ptr (cast address : u64) : (MutPtr i32))]
      [i : i64 0]
      [ok : bool true]
      (while (< i 128)
        (runtime.atomic-i32-add-ptr! cell (cast 1 : i32))
        (when
          (<
            (runtime.atomic-i32-fetch-add-ptr! cell (cast 1 : i32))
            (cast 1 : i32))
          (set! ok false))
        (+= i 1))
      (if ok
        0
        1))))

(define (joined-i32?) : bool
  (let
    [storage : (__tl_dyn-array i32) (__tl_make-array i32 3)]
    (unsafe
      (let
        [cell : (MutPtr i32) (ptr-offset (__tl_array-data storage) 1)]
        [address : i64 (runtime.ptr-arg (ptr-cast cell : (Ptr u8)))]
        (runtime.atomic-i32-store-ptr! cell (cast 3 : i32))
        (match (thread.spawn update-i32 address)
          [(ThreadSpawnErr _) false]
          [(ThreadSpawnOk worker)
            (let
              [local : i64 (update-i32 address)]
              [joined (thread.join worker)]
              (and
                (= local 0)
                (= (thread.join-result-value-or joined -1) 0)
                (=
                  (runtime.atomic-i32-load-ptr (ptr-cast cell : (Ptr i32)))
                  (cast 515 : i32))
                (=
                  (runtime.atomic-i32-cas-ptr!
                    cell
                    (cast 514 : i32)
                    (cast 9 : i32))
                  (cast 515 : i32))
                (=
                  (runtime.atomic-i32-cas-ptr!
                    cell
                    (cast 515 : i32)
                    (cast 9 : i32))
                  (cast 515 : i32))
                (= (array-ref storage 1) (cast 9 : i32))
                (= (array-ref storage 0) (cast 0 : i32))
                (= (array-ref storage 2) (cast 0 : i32))))])))))

(define (update-i64 [address : i64]) : i64
  (unsafe
    (let
      [cell : (MutPtr i64) (int->ptr (cast address : u64) : (MutPtr i64))]
      [i : i64 0]
      [ok : bool true]
      (while (< i 128)
        (runtime.atomic-i64-add-ptr! cell 1)
        (when (< (runtime.atomic-i64-fetch-add-ptr! cell 1) 1) (set! ok false))
        (+= i 1))
      (if ok
        0
        1))))

(define (joined-i64?) : bool
  (let
    [storage : (__tl_dyn-array i64) (__tl_make-array i64 3)]
    (unsafe
      (let
        [cell : (MutPtr i64) (ptr-offset (__tl_array-data storage) 1)]
        [address : i64 (runtime.ptr-arg (ptr-cast cell : (Ptr u8)))]
        (runtime.atomic-i64-store-ptr! cell 3)
        (match (thread.spawn update-i64 address)
          [(ThreadSpawnErr _) false]
          [(ThreadSpawnOk worker)
            (let
              [local : i64 (update-i64 address)]
              [joined (thread.join worker)]
              (and
                (= local 0)
                (= (thread.join-result-value-or joined -1) 0)
                (=
                  (runtime.atomic-i64-load-ptr (ptr-cast cell : (Ptr i64)))
                  515)
                (= (runtime.atomic-i64-cas-ptr! cell 514 9) 515)
                (= (runtime.atomic-i64-cas-ptr! cell 515 9) 515)
                (= (array-ref storage 1) 9)
                (= (array-ref storage 0) 0)
                (= (array-ref storage 2) 0)))])))))

(define (main) : i64
  (if (and (joined-i32?) (joined-i64?))
    42
    1))