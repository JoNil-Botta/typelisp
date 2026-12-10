;; #10635 negative: ptr-write! storing a borrow of a scratch array element
;; into outer storage under with-scratch must record tc-arena-store-argument-key
;; and reject with E0205 instead of stripping Borrow to i64.
(defstruct State
  (ptrs (__tl_dyn-array (Ptr u8))))

(define (stash-elem-ref! [st : (&mut s State)]) : unit
  (let
    [tmp : (__tl_dyn-array i64) (__tl_make-array i64 1)]
    (unsafe
      (ptr-write!
        (ptr-cast (__tl_array-data st.ptrs) : (MutPtr (& tmp i64)))
        (& (array-ref tmp 0))))))

(define (main) : i64
  (let
    [st : State (State (__tl_make-array (Ptr u8) 1))]
    (with-scratch (stash-elem-ref! (&mut st)) 0)
    0))