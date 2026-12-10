;; #10635: writing a Copy DefStruct (scalars + nullary enum) through `&mut`
;; and writing `u8` via `ptr-write!` into an array buffer inside a callee that
;; also allocates in the active arena does not store an arena allocation.
(import stdlib.string)

(defenum Mode
  (Idle)
  (Active))

(defstruct Usage
  (count i64)
  (mode Mode))

(defstruct State
  (usage Usage)
  (buf (__tl_dyn-array u8)))

(define (record-step! [st : (&mut s State)] [n : i64]) : i64
  (let
    [tmp : String (string.int->string n)]
    (set! st.usage (Usage (+ st.usage.count 1) (Mode.Active)))
    (unsafe
      (ptr-write! (ptr-offset (__tl_array-data st.buf) 0) (cast 41 : u8)))
    (string.string-length (& tmp))))

(define (main) : i64
  (let
    [st : State (State (Usage 0 (Mode.Idle)) (__tl_make-array u8 4))]
    (with-scratch
      (let
        [_len : i64 (record-step! (&mut st) 12345)]
        0))
    (+ st.usage.count (cast (array-ref st.buf 0) : i64))))