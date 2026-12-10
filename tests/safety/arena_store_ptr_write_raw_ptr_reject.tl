;; #10635: ptr-write! storing a raw pointer into outer storage under
;; with-scratch must still record tc-arena-store-argument-key and reject (E0205).
(defstruct State
  (label String)
  (ptrs (__tl_dyn-array (Ptr u8))))

(define (stash-ptr! [st : (&mut s State)]) : unit
  (let
    [tmp : (__tl_dyn-array u8) (__tl_make-array u8 4)]
    (unsafe
      (ptr-write!
        (__tl_array-data st.ptrs)
        (ptr-cast (__tl_array-data tmp) : (Ptr u8))))))

(define (main) : i64
  (let
    [st : State (State "init" (__tl_make-array (Ptr u8) 1))]
    (with-scratch (stash-ptr! (&mut st)) 0)
    0))