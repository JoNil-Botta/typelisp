;; A Copy payload matched through a shared reference is a snapshot, even when
;; the arm passes a struct by &mut to a callee that writes the scrutinee
;; through a MutPtr stored in that struct. The callee's write goes through a
;; loaded pointer, so its memory summary is unknown and copy_fwd must treat
;; the call as a clobber. (The frame-slot call exemption itself is pinned by
;; copy_fwd unit mode 25.)
;; Expected exit 14 at --opt-level 0, 1, 2 and s.
(defenum V
  (VA i64)
  (VB i64))

(defenum I
  (Bin i64 V V)
  (Mv i64 V))

(defstruct Holder
  (p (MutPtr I)))

(define (v-val [v : (& V)]) : i64
  (match v
    [(VA x) x]
    [(VB x) (* 2 x)]))

(define (write-through! [h : (&mut Holder)] [n : i64]) : unit
  (unsafe
    (ptr-write! h.p (Mv n (VB n)))))

(define (via-holder [cell : (& I)] [h : (&mut Holder)]) : i64
  (match cell
    [(Bin _ l r)
      (write-through! h 50)
      (+ (v-val (& l)) (v-val (& r)))]
    [(Mv _ _) 1000]))

(define (main) : i64
  (let
    [c : I (Bin 1 (VA 4) (VB 5))]
    [h : Holder
      (Holder
        (unsafe
          (ptr-addr-of c)))]
    [r : i64 (via-holder (& c) (&mut h))]
    ;; r = 4 + 10 = 14; the cell now holds (Mv 50 ...), which adds 0.
    (+
      r
      (match (& c)
        [(Mv n _) (- n 50)]
        [(Bin _ _ _) 100]))))