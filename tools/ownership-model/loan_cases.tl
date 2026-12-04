;; Shared input construction only: no transfer, liveness or expected decisions.
;; 32 direct configurations, 20 sibling configurations, 8 three-deep chains.
;; Parent modes are structurally valid; invalid mode relationships have their
;; own malformed-input tests rather than being hidden in execution comparisons.
(import loan_model as model)

(define (side [right? : bool]) : model.Cell
  (if right?
    model.Cell.Right
    model.Cell.Left))

(define (configuration [code : i64]) : (Array model.Loan 3)
  (let
    [topology : i64
      (if (< code 32)
        0
        (if (< code 52)
          1
          2))]
    [within : i64
      (if (= topology 0)
        code
        (if (= topology 1)
          (- code 32)
          (- code 52)))]
    [permission : i64
      (if (= topology 2)
        (/ within 2)
        (/ within 4))]
    [exclusive : i64
      (cond
        [(= topology 0) permission]
        [(= topology 1)
          (if (= permission 0)
            0
            (- (* permission 2) 1))]
        [else (- (shl 1 permission) 1)])]
    [first : model.Cell (side (!= (bit-and within 1) 0))]
    [second : model.Cell
      (if (= topology 2)
        first
        (side (!= (bit-and within 2) 0)))]
    (array
      (model.Loan model.Cell.Whole (!= (bit-and exclusive 1) 0) -1)
      (model.Loan
        first
        (!= (bit-and exclusive 2) 0)
        (if (= topology 0)
          -1
          0))
      (model.Loan
        second
        (!= (bit-and exclusive 4) 0)
        (if (= topology 0)
          -1
          (if (= topology 1)
            0
            1))))))

(define (trace
  [loans : (& loans (Array model.Loan 3))]
  [retained : i64]
  [action : i64]) : (__tl_dyn-array model.Event)
  (let
    [keeps : i64
      (+
        (+
          (if (!= (bit-and retained 1) 0)
            1
            0)
          (if (!= (bit-and retained 2) 0)
            1
            0))
        (if (!= (bit-and retained 4) 0)
          1
          0))]
    [out : (__tl_dyn-array model.Event)
      (__tl_make-array
        model.Event
        (+
          (+ 3 keeps)
          (if (= action 0)
            0
            1)))]
    [index : i64 0]
    [position : i64 3]
    (begin
      (while (< index 3)
        (begin
          (set!
            (array-ref out index)
            (if (< (array-ref loans index).parent 0)
              (model.Event.Borrow index)
              (model.Event.Reborrow index)))
          (set! index (+ index 1))))
      (unless
        (= action 0)
        (begin
          (set!
            (array-ref out position)
            (match action
              [1 (model.Event.Read model.Cell.Whole)]
              [2 (model.Event.Read model.Cell.Left)]
              [3 (model.Event.Read model.Cell.Right)]
              [4 (model.Event.Write model.Cell.Whole)]
              [5 (model.Event.Write model.Cell.Left)]
              [6 (model.Event.Write model.Cell.Right)]
              [_ (model.Event.ReadThrough 2 (array-ref loans 2).cell)]))
          (set! position (+ position 1))))
      (set! index 0)
      (while (< index 3)
        (begin
          (unless
            (= (bit-and retained (shl 1 index)) 0)
            (begin
              (set! (array-ref out position) (model.Event.Keep index))
              (set! position (+ position 1))))
          (set! index (+ index 1))))
      out)))

;; `trace` with the referent's reference overwritten (`Kill`) after the
;; first AT issues (1..3), and four more actions through each loan's own
;; cell: 8 writes through loan 0, 9 through loan 1, 10 reads through loan 0,
;; 11 writes through loan 2.
(define (kill-trace
  [loans : (& loans (Array model.Loan 3))]
  [retained : i64]
  [action : i64]
  [at : i64]) : (__tl_dyn-array model.Event)
  (let
    [base : (__tl_dyn-array model.Event)
      (trace
        loans
        retained
        (if (< action 8)
          action
          7))]
    [out : (__tl_dyn-array model.Event)
      (__tl_make-array model.Event (+ (array-length base) 1))]
    [from : i64 0]
    [to : i64 0]
    (begin
      (while (<= from (array-length base))
        (begin
          (when
            (= from at)
            (begin
              (set! (array-ref out to) model.Event.Kill)
              (set! to (+ to 1))))
          (when
            (< from (array-length base))
            (begin
              (set!
                (array-ref out to)
                (if (and (= from 3) (>= action 8))
                  (match action
                    [8 (model.Event.WriteThrough 0 (array-ref loans 0).cell)]
                    [9 (model.Event.WriteThrough 1 (array-ref loans 1).cell)]
                    [10 (model.Event.ReadThrough 0 (array-ref loans 0).cell)]
                    [_ (model.Event.WriteThrough 2 (array-ref loans 2).cell)])
                  (array-ref base from)))
              (set! to (+ to 1))))
          (set! from (+ from 1))))
      out)))

(define (witness-loans [mode : i64]) : (Array model.Loan 3)
  (cond
    [(< mode 2) (configuration 48)]
    [(< mode 4)
      (array
        (model.Loan model.Cell.Whole false -1)
        (model.Loan model.Cell.Left (= mode 2) -1)
        (model.Loan model.Cell.Right false -1))]
    [(= mode 4) (configuration 56)]
    [(< mode 7) (configuration 58)]
    [else (configuration 26)]))

(define (witness-trace [mode : i64]) : (__tl_dyn-array model.Event)
  (match mode
    [0
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Reborrow 1)
        (model.Event.Reborrow 2)
        (model.Event.Keep 1))]
    [1
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Reborrow 1)
        (model.Event.Reborrow 2))]
    [2
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Borrow 1)
        (model.Event.Borrow 2)
        (model.Event.Keep 0))]
    [3
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Borrow 1)
        (model.Event.Borrow 2)
        (model.Event.Keep 0))]
    [4
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Reborrow 1)
        (model.Event.Reborrow 2)
        (model.Event.Write model.Cell.Right)
        (model.Event.Keep 2))]
    [5
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Reborrow 1)
        (model.Event.Reborrow 2)
        (model.Event.WriteThrough 2 model.Cell.Left)
        (model.Event.Keep 1))]
    [6
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Reborrow 1)
        (model.Event.Reborrow 2)
        (model.Event.Keep 2)
        (model.Event.Write model.Cell.Whole))]
    [_
      (__tl_make-array
        (model.Event.Borrow 0)
        (model.Event.Borrow 1)
        (model.Event.Borrow 2)
        (model.Event.Keep 1)
        (model.Event.Keep 2))]))

;; Issue loan ID by its own operation: a borrow, or a reborrow of its parent.
(define (issue [loans : (& loans (Array model.Loan 3))] [id : i64]) : model.Event
  (if (< (array-ref loans id).parent 0)
    (model.Event.Borrow id)
    (model.Event.Reborrow id)))

;; Store a fresh issue of loan ID into reference TEMPORARY and move it into
;; reference HOLDER, the move reading the temporary's one loan.
(define (store-issue!
  [out : (&mut out (__tl_dyn-array model.Event))]
  [loans : (& loans (Array model.Loan 3))]
  [id : i64]
  [temporary : i64]
  [holder : i64]) : unit
  (begin
    (__tl_array-push! (deref out) (issue loans id))
    (__tl_array-push! (deref out) (model.Event.StoreRef temporary))
    (__tl_array-push! (deref out) (model.Event.KeepVia id temporary))
    (__tl_array-push! (deref out) (model.Event.MoveRef temporary holder))))

;; ACTION 1..5 (0 is none): read or write the whole cell, read or write the
;; left one, write the right one.
(define (holder-action!
  [out : (&mut out (__tl_dyn-array model.Event))]
  [action : i64]) : unit
  (match action
    [1 (__tl_array-push! (deref out) (model.Event.Read model.Cell.Whole))]
    [2 (__tl_array-push! (deref out) (model.Event.Write model.Cell.Whole))]
    [3 (__tl_array-push! (deref out) (model.Event.Read model.Cell.Left))]
    [4 (__tl_array-push! (deref out) (model.Event.Write model.Cell.Left))]
    [5 (__tl_array-push! (deref out) (model.Event.Write model.Cell.Right))]
    [_ unit]))

;; Uses of reference HOLDER naming loans 0, 1 when OVER?, and 2.
(define (holder-uses!
  [out : (&mut out (__tl_dyn-array model.Event))]
  [over? : bool]
  [holder : i64]) : unit
  (begin
    (__tl_array-push! (deref out) (model.Event.KeepVia 0 holder))
    (when over? (__tl_array-push! (deref out) (model.Event.KeepVia 1 holder)))
    (__tl_array-push! (deref out) (model.Event.KeepVia 2 holder))))

;; A reference H (holder 2) holds loan 0, stored through temporary 0, and with
;; SHAPE 1 or 3 is then overwritten with loan 1 through temporary 1. Its value
;; is read (H's uses name the loan it holds) and reborrowed: loan 2 is issued
;; and stored into temporary T (holder 3). T's uses name loans 0, 1 when H was
;; overwritten, and 2, as its origin does. With SHAPE 2, 3 or 5 T is moved
;; into X (holder 4) and used there; with SHAPE 4 or 5 H is overwritten with
;; loan 1 after the reborrow; otherwise loan 1 is issued last. ACTION
;; (`holder-action!`) runs at POSITION 0 (before H's read), 1 (after T's
;; store) or 2 (before the last uses).
(define (holder-trace
  [loans : (& loans (Array model.Loan 3))]
  [shape : i64]
  [action : i64]
  [position : i64]) : (__tl_dyn-array model.Event)
  (let
    [over? : bool (or (= shape 1) (= shape 3))]
    [kept? : bool (or (= shape 2) (= shape 3) (= shape 5))]
    [late? : bool (or (= shape 4) (= shape 5))]
    [out : (__tl_dyn-array model.Event) (__tl_make-array model.Event 0)]
    (begin
      (store-issue! (&mut out) loans 0 0 2)
      (when over? (store-issue! (&mut out) loans 1 1 2))
      (when (= position 0) (holder-action! (&mut out) action))
      (__tl_array-push!
        out
        (model.Event.KeepVia
          (if over?
            1
            0)
          2))
      (__tl_array-push! out (model.Event.ReadRef 2))
      (__tl_array-push! out (issue loans 2))
      (__tl_array-push! out (model.Event.StoreRef 3))
      (when (= position 1) (holder-action! (&mut out) action))
      (when
        kept?
        (holder-uses! (&mut out) over? 3)
        (__tl_array-push! out (model.Event.MoveRef 3 4)))
      (when late? (store-issue! (&mut out) loans 1 1 2))
      (when (= position 2) (holder-action! (&mut out) action))
      (holder-uses!
        (&mut out)
        over?
        (if kept?
          4
          3))
      ;; Every loan has one definition.
      (unless (or over? late?) (__tl_array-push! out (issue loans 1)))
      out)))

;; Two reborrows interleaved as a store `*O = &mut *X` emits them: X (holder 2)
;; holds loan 0 and is read, loan 1 is issued, then the empty reference O
;; (holder 1) is read with a use naming loan 2, loan 1 is used, and loan 2 is
;; issued and stored into T (holder 3). T holds X's loan and both issues, so
;; T's uses name loans 0, 1 and 2. The window after O's read is not O's
;; reborrow: T's demands of loans 0 and 1 must not end at T's store. ACTION
;; (`holder-action!`) runs at POSITION 0 (before X's read), 1 (between the two
;; reads) or 2 (before T's uses).
(define (interleaved-trace
  [loans : (& loans (Array model.Loan 3))]
  [action : i64]
  [position : i64]) : (__tl_dyn-array model.Event)
  (let
    [out : (__tl_dyn-array model.Event) (__tl_make-array model.Event 0)]
    (begin
      (store-issue! (&mut out) loans 0 0 2)
      (__tl_array-push! out (model.Event.StoreRef 1))
      (when (= position 0) (holder-action! (&mut out) action))
      (__tl_array-push! out (model.Event.KeepVia 0 2))
      (__tl_array-push! out (model.Event.ReadRef 2))
      (__tl_array-push! out (issue loans 1))
      (when (= position 1) (holder-action! (&mut out) action))
      (__tl_array-push! out (model.Event.KeepVia 2 1))
      (__tl_array-push! out (model.Event.ReadRef 1))
      (__tl_array-push! out (model.Event.Keep 1))
      (__tl_array-push! out (issue loans 2))
      (__tl_array-push! out (model.Event.StoreRef 3))
      (when (= position 2) (holder-action! (&mut out) action))
      (holder-uses! (&mut out) true 3)
      out)))