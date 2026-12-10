;; #10635 negative: ptr-write! storing a borrow of a scratch Box's deref into
;; outer storage under with-scratch must record tc-arena-store-argument-key and
;; reject with E0205 instead of stripping Borrow to i64.
(defstruct State
  (ptrs (__tl_dyn-array (Ptr u8))))

(define (stash-box-ref! [st : (&mut s State)]) : unit
  (let
    [b : (Box i64) (box 42)]
    (unsafe
      (ptr-write!
        (ptr-cast (__tl_array-data st.ptrs) : (MutPtr (& b i64)))
        (& (deref b))))))

(define (main) : i64
  (let
    [st : State (State (__tl_make-array (Ptr u8) 1))]
    (with-scratch (stash-box-ref! (&mut st)) 0)
    0))