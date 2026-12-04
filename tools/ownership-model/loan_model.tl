;; Independent concrete loan semantics over two cells and three loan slots.
;; No production imports, CFG lattice, worklist or abstract transfer rules.
;; Each issued capability gets a fresh dynamic token. Finite traces represent
;; individual executions, including repeated visits to a static borrow site.
;; The two cells are the referent of one reference. Overwriting that reference
;; (`Kill`) makes them name new memory: each token records the referent
;; generation it reaches, a direct borrow the current one and a reborrow its
;; parent token's. A token of an earlier generation (killed) still serves its
;; holders; it can conflict only with a plain access of the cells and with an
;; access or issue through a token it actually depends on.
;; Five references (holders) hold tokens as values. A reference stored whole
;; (`StoreRef`) holds the tokens issued since the last store or move, and, when
;; it was computed from a reference read since then (`ReadRef`, a reborrow
;; through it), the tokens that reference holds. A use through a holder
;; (`KeepVia`) keeps exactly the token of that loan it holds.
(defenum Cell
  (Whole)
  (Left)
  (Right))

(defstruct Loan
  (cell Cell)
  (exclusive bool)
  (parent i64))

(defenum Event
  (Read Cell)
  (Write Cell)
  (Consume Cell)
  (Invalidate Cell)
  (Borrow i64)
  (Reborrow i64)
  (Keep i64)
  ;; A use of a reference that may carry this loan: it keeps an issued token
  ;; alive but needs none, since this path may carry another loan.
  (MayKeep i64)
  (ReadThrough i64 Cell)
  (WriteThrough i64 Cell)
  (End i64)
  (Kill)
  ;; Read reference HOLDER's value, for the next StoreRef.
  (ReadRef i64)
  ;; Store a new value into reference HOLDER.
  (StoreRef i64)
  ;; Move reference FROM's value into reference TO.
  (MoveRef i64 i64)
  ;; A use of reference HOLDER that may carry loan ID.
  (KeepVia i64 i64))

(defstruct Memory
  (left bool)
  (right bool)
  (tokens (Array i64 3))
  (parents (Array i64 3))
  (next i64)
  ;; Per slot, the referent generation its token reaches.
  (generations (Array i64 3))
  (generation i64)
  ;; Per holder and slot (holder * 3 + slot), the token it holds, or 0.
  (held (Array i64 15))
  ;; The references read since the last store or move (bit H for holder H),
  ;; and the tokens issued since then per slot. A store reads several when
  ;; another reference is read between its source's read and its store.
  (readers i64)
  (fresh (Array i64 3)))

(define (holders) : i64
  5)

(define (memory [left : bool] [right : bool]) : Memory
  (Memory
    left
    right
    (array 0 0 0)
    (array 0 0 0)
    1
    (array 0 0 0)
    0
    (array 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0)
    0
    (array 0 0 0)))

;; The token of SLOT a reference read since the last store holds, or 0.
(define (read-token [memory : (& memory Memory)] [slot : i64]) : i64
  (let
    [read : i64 0]
    [token : i64 0]
    (begin
      (while (< read (holders))
        (begin
          (when
            (and (= token 0) (!= (bit-and memory.readers (shl 1 read)) 0))
            (set! token (array-ref memory.held (+ (* read 3) slot))))
          (set! read (+ read 1))))
      token)))

(define (killed? [memory : (& memory Memory)] [slot : i64]) : bool
  (and
    (> (array-ref memory.tokens slot) 0)
    (< (array-ref memory.generations slot) memory.generation)))

(defenum Outcome
  (Accepted bool bool)
  (Rejected i64)
  (InvalidInput))

;; Concrete execution observations, never abstract facts. Three entries per
;; event record the actual generation tokens before and after a successful
;; step. Before rows include last-use expiry from the preceding step; after
;; rows precede expiry. Only rows below completed are after-state witnesses.
(defstruct Observation
  (before (__tl_dyn-array i64))
  (after (__tl_dyn-array i64))
  (before-parents (__tl_dyn-array i64))
  (after-parents (__tl_dyn-array i64))
  ;; 1 where the token at that row is killed, else 0.
  (before-killed (__tl_dyn-array i64))
  (after-killed (__tl_dyn-array i64))
  (completed i64)
  ;; -1 means the whole trace executed; -2 is invalid input.
  (failure i64))

(define (contains? [outer : Cell] [inner : Cell]) : bool
  (match outer
    [(Cell.Whole) true]
    [(Cell.Left)
      (match inner
        [(Cell.Left) true]
        [_ false])]
    [(Cell.Right)
      (match inner
        [(Cell.Right) true]
        [_ false])]))

(define (overlap? [a : Cell] [b : Cell]) : bool
  (or (contains? a b) (contains? b a)))

(define (ready? [memory : (& memory Memory)] [cell : Cell]) : bool
  (match cell
    [(Cell.Whole) (and memory.left memory.right)]
    [(Cell.Left) memory.left]
    [(Cell.Right) memory.right]))

(define (write! [memory : (&mut memory Memory)] [cell : Cell] [value : bool]) : unit
  (match cell
    [(Cell.Whole)
      (begin
        (set! memory.left value)
        (set! memory.right value))]
    [(Cell.Left) (set! memory.left value)]
    [(Cell.Right) (set! memory.right value)]))

;; Follow actual generation links. Reissuing a parent cannot make an old child
;; valid again even when its static loan index has not changed.
(define (live?
  [loans : (& loans (Array Loan 3))]
  [memory : (& memory Memory)]
  [loan : i64]) : bool
  (let
    [current : i64 loan]
    (begin
      (while (>= current 0)
        (begin
          (unless (> (array-ref memory.tokens current) 0) (return false))
          (let
            [parent : i64 (array-ref loans current).parent]
            (begin
              (when
                (and
                  (>= parent 0)
                  (!=
                    (array-ref memory.parents current)
                    (array-ref memory.tokens parent)))
                (return false))
              (set! current parent)))))
      true)))

(define (depends-on?
  [loans : (& loans (Array Loan 3))]
  [memory : (& memory Memory)]
  [child : i64]
  [token : i64]) : bool
  (let
    [current : i64 child]
    (begin
      (while (>= current 0)
        (begin
          (when (= (array-ref memory.tokens current) token) (return true))
          (let
            [parent : i64 (array-ref loans current).parent]
            (if (and
              (>= parent 0)
              (=
                (array-ref memory.parents current)
                (array-ref memory.tokens parent)))
              (set! current parent)
              (set! current (- 0 1))))))
      false)))

;; Scan an actual execution suffix for uses of THIS dynamic token. This is
;; deliberately not a backward CFG analysis. A later direct borrow overwrites
;; that slot's identity; a reborrow first uses its parent's current capability.
;; Keeping/ending a child also retains the exact parent generation it uses.
(define (needed-later?
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [memory : (& memory Memory)]
  [trace : (& trace (__tl_dyn-array Event))]
  [start : i64]
  [loan : i64]) : bool
  (let
    [token : i64 (array-ref memory.tokens loan)]
    [carries : (Array bool 3) (array false false false)]
    ;; Per holder and slot: it holds that slot's current token, which
    ;; depends on TOKEN. Then the same for the tokens issued since the last
    ;; store or move, and the reference read since then.
    [holds : (Array bool 15)
      (array
        false
        false
        false
        false
        false
        false
        false
        false
        false
        false
        false
        false
        false
        false
        false)]
    [fresh : (Array bool 3) (array false false false)]
    [readers : i64 memory.readers]
    [index : i64 0]
    (begin
      (when (= token 0) (return false))
      (while (< index count)
        (begin
          (set!
            (array-ref carries index)
            (and
              (> (array-ref memory.tokens index) 0)
              (depends-on? loans memory index token)))
          (set!
            (array-ref fresh index)
            (and
              (array-ref carries index)
              (= (array-ref memory.fresh index) (array-ref memory.tokens index))))
          (let
            [holder : i64 0]
            (while (< holder (holders))
              (begin
                (set!
                  (array-ref holds (+ (* holder 3) index))
                  (and
                    (array-ref carries index)
                    (=
                      (array-ref memory.held (+ (* holder 3) index))
                      (array-ref memory.tokens index))))
                (set! holder (+ holder 1)))))
          (set! index (+ index 1))))
      (set! index start)
      (while (< index (array-length trace))
        (begin
          (match (array-ref trace index)
            [(Event.Borrow id)
              (begin
                (set! (array-ref carries id) false)
                (set! (array-ref fresh id) false))]
            [(Event.Reborrow id)
              (begin
                (when
                  (array-ref carries (array-ref loans id).parent)
                  (return true))
                (set! (array-ref carries id) false)
                (set! (array-ref fresh id) false))]
            [(Event.ReadRef holder)
              (set! readers (bit-or readers (shl 1 holder)))]
            [(Event.StoreRef holder)
              (let
                [slot : i64 0]
                (begin
                  (while (< slot 3)
                    (begin
                      (set!
                        (array-ref holds (+ (* holder 3) slot))
                        (or
                          (array-ref fresh slot)
                          (let
                            [read : i64 0]
                            [found : bool false]
                            (begin
                              (while (< read (holders))
                                (begin
                                  (when
                                    (and
                                      (!= (bit-and readers (shl 1 read)) 0)
                                      (array-ref holds (+ (* read 3) slot)))
                                    (set! found true))
                                  (set! read (+ read 1))))
                              found))))
                      (set! (array-ref fresh slot) false)
                      (set! slot (+ slot 1))))
                  (set! readers 0)))]
            [(Event.MoveRef from to)
              (let
                [slot : i64 0]
                (begin
                  (while (< slot 3)
                    (begin
                      (set!
                        (array-ref holds (+ (* to 3) slot))
                        (array-ref holds (+ (* from 3) slot)))
                      (set! (array-ref holds (+ (* from 3) slot)) false)
                      (set! (array-ref fresh slot) false)
                      (set! slot (+ slot 1))))
                  (set! readers 0)))]
            [(Event.KeepVia id holder)
              (when (array-ref holds (+ (* holder 3) id)) (return true))]
            [(Event.Keep id) (when (array-ref carries id) (return true))]
            [(Event.MayKeep id) (when (array-ref carries id) (return true))]
            [(Event.ReadThrough id _)
              (when (array-ref carries id) (return true))]
            [(Event.WriteThrough id _)
              (when (array-ref carries id) (return true))]
            [(Event.End id)
              (begin
                (when (array-ref carries id) (return true))
                (set! (array-ref carries id) false))]
            [_ unit])
          (set! index (+ index 1))))
      false)))

(define (expire!
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [memory : (&mut memory Memory)]
  [trace : (& trace (__tl_dyn-array Event))]
  [start : i64]) : unit
  (let
    [needed : (Array bool 3) (array false false false)]
    [index : i64 0]
    (begin
      ;; Decide against one concrete state before retiring any parent token.
      (while (< index count)
        (begin
          (set!
            (array-ref needed index)
            (needed-later? loans count (& memory) trace start index))
          (set! index (+ index 1))))
      (set! index 0)
      (while (< index count)
        (begin
          (unless
            (array-ref needed index)
            (begin
              (set! (array-ref memory.tokens index) 0)
              (set! (array-ref memory.parents index) 0)))
          (set! index (+ index 1)))))))

(define (permitted?
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [memory : (& memory Memory)]
  [cell : Cell]
  [write : bool]
  [grant : i64]) : bool
  (let
    [index : i64 0]
    (begin
      (while (< index count)
        (begin
          (when
            (and
              (> (array-ref memory.tokens index) 0)
              (overlap? cell (array-ref loans index).cell)
              (or write (array-ref loans index).exclusive)
              (not
                (and
                  (>= grant 0)
                  (depends-on?
                    loans
                    memory
                    grant
                    (array-ref memory.tokens index))))
              ;; GRANT -3 is a plain access, -1 a direct borrow.
              (or
                (not (killed? memory index))
                (= grant (- 0 3))
                (and
                  (>= grant 0)
                  (depends-on?
                    loans
                    memory
                    index
                    (array-ref memory.tokens grant)))))
            (return false))
          (set! index (+ index 1))))
      true)))

;; A static loan executed again while its earlier token is still needed (a
;; borrow site on a loop path, its old token retained by a child) issues a
;; second token. Two shared tokens of one loan cover the same cell with the
;; same authority and parent generation, so the slot keeps the held token for
;; both, and it lives while either is needed. Two exclusive tokens of one loan
;; would alias, so that issue fails, as does a shared one whose parent
;; generation has changed.
(define (issue!
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [memory : (&mut memory Memory)]
  [id : i64]) : bool
  (let
    [parent : i64 (array-ref loans id).parent]
    [cell : Cell (array-ref loans id).cell]
    [held : bool (> (array-ref memory.tokens id) 0)]
    (begin
      (unless
        (and
          (or
            (not held)
            (and
              (not (array-ref loans id).exclusive)
              (or
                (< parent 0)
                (=
                  (array-ref memory.parents id)
                  (array-ref memory.tokens parent)))))
          (ready? (& memory) cell)
          (or
            (< parent 0)
            (and
              (live? loans (& memory) parent)
              (or
                (not (array-ref loans id).exclusive)
                (array-ref loans parent).exclusive)))
          (permitted?
            loans
            count
            (& memory)
            cell
            (array-ref loans id).exclusive
            parent))
        (return false))
      (unless
        held
        (set! (array-ref memory.tokens id) memory.next)
        (set!
          (array-ref memory.parents id)
          (if (< parent 0)
            0
            (array-ref memory.tokens parent)))
        (set!
          (array-ref memory.generations id)
          (if (< parent 0)
            memory.generation
            (array-ref memory.generations parent)))
        (set! memory.next (+ memory.next 1)))
      true)))

(define (event-id [event : Event]) : i64
  (match event
    [(Event.Borrow id) id]
    [(Event.Reborrow id) id]
    [(Event.Keep id) id]
    [(Event.MayKeep id) id]
    [(Event.ReadThrough id _) id]
    [(Event.WriteThrough id _) id]
    [(Event.End id) id]
    [(Event.KeepVia id _) id]
    [_ (- 0 1)]))

(define (input-valid?
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [trace : (& trace (__tl_dyn-array Event))]) : bool
  (let
    [index : i64 0]
    (begin
      (unless
        (and (>= count 0) (<= count 3) (<= (array-length trace) 128))
        (return false))
      (while (< index count)
        (let
          [parent : i64 (array-ref loans index).parent]
          (begin
            (unless (and (>= parent (- 0 1)) (< parent index)) (return false))
            (when
              (and
                (>= parent 0)
                (not
                  (contains?
                    (array-ref loans parent).cell
                    (array-ref loans index).cell)))
              (return false))
            (set! index (+ index 1)))))
      (set! index 0)
      (while (< index (array-length trace))
        (let
          [event : Event (array-ref trace index)]
          [id : i64 (event-id event)]
          (begin
            (unless
              (match event
                [(Event.Read _) true]
                [(Event.Write _) true]
                [(Event.Consume _) true]
                [(Event.Invalidate _) true]
                [(Event.Kill) true]
                [(Event.ReadRef holder)
                  (and (>= holder 0) (< holder (holders)))]
                [(Event.StoreRef holder)
                  (and (>= holder 0) (< holder (holders)))]
                [(Event.MoveRef from to)
                  (and
                    (>= from 0)
                    (< from (holders))
                    (>= to 0)
                    (< to (holders))
                    (!= from to))]
                [(Event.KeepVia id holder)
                  (and
                    (>= id 0)
                    (< id count)
                    (>= holder 0)
                    (< holder (holders)))]
                [_ (and (>= id 0) (< id count))])
              (return false))
            (match event
              [(Event.Borrow loan)
                (unless (< (array-ref loans loan).parent 0) (return false))]
              [(Event.Reborrow loan)
                (unless (>= (array-ref loans loan).parent 0) (return false))]
              [_ unit])
            (set! index (+ index 1)))))
      true)))

(define (step!
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [memory : (&mut memory Memory)]
  [trace : (& trace (__tl_dyn-array Event))]
  [index : i64]) : bool
  (match (array-ref trace index)
    [(Event.Read cell)
      (and
        (ready? (& memory) cell)
        (permitted? loans count (& memory) cell false (- 0 3)))]
    [(Event.Write cell)
      (if (permitted? loans count (& memory) cell true (- 0 3))
        (begin
          (write! memory cell true)
          true)
        false)]
    [(Event.Consume cell)
      (if (and
        (ready? (& memory) cell)
        (permitted? loans count (& memory) cell true (- 0 3)))
        (begin
          (write! memory cell false)
          true)
        false)]
    [(Event.Invalidate cell)
      (if (permitted? loans count (& memory) cell true (- 0 3))
        (begin
          (write! memory cell false)
          true)
        false)]
    [(or (Event.Borrow id) (Event.Reborrow id))
      (if (issue! loans count memory id)
        (begin
          (set! (array-ref memory.fresh id) (array-ref memory.tokens id))
          true)
        false)]
    [(Event.Keep id) (live? loans (& memory) id)]
    [(Event.MayKeep _) true]
    [(Event.Kill)
      (begin
        (set! memory.generation (+ memory.generation 1))
        true)]
    [(Event.ReadRef holder)
      (begin
        (set! memory.readers (bit-or memory.readers (shl 1 holder)))
        true)]
    [(Event.StoreRef holder)
      (let
        [slot : i64 0]
        (begin
          (while (< slot 3)
            (begin
              (set!
                (array-ref memory.held (+ (* holder 3) slot))
                (cond
                  [(> (array-ref memory.fresh slot) 0)
                    (array-ref memory.fresh slot)]
                  [else (read-token (& memory) slot)]))
              (set! (array-ref memory.fresh slot) 0)
              (set! slot (+ slot 1))))
          (set! memory.readers 0)
          true))]
    [(Event.MoveRef from to)
      (let
        [slot : i64 0]
        (begin
          (while (< slot 3)
            (begin
              (set!
                (array-ref memory.held (+ (* to 3) slot))
                (array-ref memory.held (+ (* from 3) slot)))
              (set! (array-ref memory.held (+ (* from 3) slot)) 0)
              (set! (array-ref memory.fresh slot) 0)
              (set! slot (+ slot 1))))
          (set! memory.readers 0)
          true))]
    [(Event.KeepVia _ _) true]
    [(Event.ReadThrough id cell)
      (and
        (live? loans (& memory) id)
        (contains? (array-ref loans id).cell cell)
        (ready? (& memory) cell)
        (permitted? loans count (& memory) cell false id))]
    [(Event.WriteThrough id cell)
      (if (and
        (live? loans (& memory) id)
        (array-ref loans id).exclusive
        (contains? (array-ref loans id).cell cell)
        (permitted? loans count (& memory) cell true id))
        (begin
          (write! memory cell true)
          true)
        false)]
    [(Event.End id)
      (if (and
        (live? loans (& memory) id)
        (not (needed-later? loans count (& memory) trace (+ index 1) id)))
        (begin
          (set! (array-ref memory.tokens id) 0)
          (set! (array-ref memory.parents id) 0)
          true)
        false)]))

(define (execute
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [trace : (& trace (__tl_dyn-array Event))]
  [left : bool]
  [right : bool]) : Outcome
  (if (not (input-valid? loans count trace))
    Outcome.InvalidInput
    (let
      [memory : Memory (memory left right)]
      [index : i64 0]
      (begin
        (while (< index (array-length trace))
          (begin
            (unless
              (step! loans count (&mut memory) trace index)
              (return (Outcome.Rejected index)))
            (expire! loans count (&mut memory) trace (+ index 1))
            (set! index (+ index 1))))
        (Outcome.Accepted memory.left memory.right)))))

(define (observe
  [loans : (& loans (Array Loan 3))]
  [count : i64]
  [trace : (& trace (__tl_dyn-array Event))]
  [left : bool]
  [right : bool]) : Observation
  (if (not (input-valid? loans count trace))
    (Observation
      (__tl_make-array i64 0)
      (__tl_make-array i64 0)
      (__tl_make-array i64 0)
      (__tl_make-array i64 0)
      (__tl_make-array i64 0)
      (__tl_make-array i64 0)
      0
      -2)
    (let
      [cells : i64 (* 3 (array-length trace))]
      [before : (__tl_dyn-array i64) (__tl_make-array i64 cells)]
      [after : (__tl_dyn-array i64) (__tl_make-array i64 cells)]
      [before-parents : (__tl_dyn-array i64) (__tl_make-array i64 cells)]
      [after-parents : (__tl_dyn-array i64) (__tl_make-array i64 cells)]
      [before-killed : (__tl_dyn-array i64) (__tl_make-array i64 cells)]
      [after-killed : (__tl_dyn-array i64) (__tl_make-array i64 cells)]
      [memory : Memory (memory left right)]
      [index : i64 0]
      (begin
        (while (< index (array-length trace))
          (let
            [loan : i64 0]
            (begin
              (while (< loan count)
                (begin
                  (set!
                    (array-ref before (+ (* 3 index) loan))
                    (array-ref memory.tokens loan))
                  (set!
                    (array-ref before-parents (+ (* 3 index) loan))
                    (array-ref memory.parents loan))
                  (set!
                    (array-ref before-killed (+ (* 3 index) loan))
                    (if (killed? (& memory) loan)
                      1
                      0))
                  (set! loan (+ loan 1))))
              (unless
                (step! loans count (&mut memory) trace index)
                (return
                  (Observation
                    before
                    after
                    before-parents
                    after-parents
                    before-killed
                    after-killed
                    index
                    index)))
              (set! loan 0)
              (while (< loan count)
                (begin
                  (set!
                    (array-ref after (+ (* 3 index) loan))
                    (array-ref memory.tokens loan))
                  (set!
                    (array-ref after-parents (+ (* 3 index) loan))
                    (array-ref memory.parents loan))
                  (set!
                    (array-ref after-killed (+ (* 3 index) loan))
                    (if (killed? (& memory) loan)
                      1
                      0))
                  (set! loan (+ loan 1))))
              (expire! loans count (&mut memory) trace (+ index 1))
              (set! index (+ index 1)))))
        (Observation
          before
          after
          before-parents
          after-parents
          before-killed
          after-killed
          index
          -1)))))