;; Local storage, forwarding and independent writes do not publish the loan.
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (a arena.Arena)
  (n i64))

(define saved : arena.Arena
  (arena.make))

(define (use [a : arena.Arena]) : i64
  (in-arena a (string.string-length (string.append "ab" "cd"))))

(define (mk) : arena.Arena
  (arena.make))

(define (local [a : arena.Arena]) : i64
  (let
    [h (Holder (mk) 1)]
    (set! h.a a)
    (use h.a)))

(define (count [dst : (&mut Holder)] [a : arena.Arena]) : i64
  (set! dst.n (use a))
  dst.n)

;; Reading the allocation target does not lend it to a disjoint field.
(defstruct Table
  (home arena.Arena)
  (item Holder))

;; The replacement becomes h.a only after the old handle is copied out.
(define (save-old [a : arena.Arena]) : unit
  (let
    [h (Holder (mk) 1)]
    [old (replace! h.a a)]
    (set! saved old)))

;; Only home receives the loan. The nested item remains independent.
(define (save-item [a : arena.Arena]) : unit
  (let
    [table (Table (mk) (Holder (mk) 1))]
    (set! table.home a)
    (set! saved table.item.a)))

(define (transfer [table : (&mut Table)]) : unit
  (in-arena
    table.home
    (let
      [old (replace! table.item (Holder (mk) 0))]
      (set! table.item old))))

;; Aggregate copy preserves field identity across disjoint fields.
(define (copy-disjoint [a : arena.Arena]) : unit
  (let
    [t1 (Table a (Holder (mk) 1))]
    [t2 t1]
    (set! saved t2.item.a)))

;; Whole-record assignment after an earlier read strong-updates all fields.
(define (overwrite-record [a : arena.Arena]) : unit
  (let
    [h (Holder a 1)]
    [_n (use h.a)]
    (set! h (Holder (mk) 2))
    (set! saved h.a)))

;; Constructor argument field identity keeps nested borrowed fields apart.
(define (ctor-field-identity [a : arena.Arena]) : unit
  (let
    [h (Holder a 1)]
    [t (Table (mk) h)]
    (set! saved t.home)))

;; Overwriting a parameter field clears only that field's loan.
(define (overwrite-param-field [h : Holder]) : unit
  (set! h.a (mk))
  (set! saved h.a))

;; Explicit user-branded arena handles follow lifetime typing, not bare loans.
(define (branded-put [dst : (&mut (arena.Arena r))] [a : (arena.Arena r)]) : unit
  (set! (deref dst) a))

(define (refresh [a : arena.Arena]) : unit
  (set! saved (arena.make))
  (let
    [_n (use a)]
    unit))

(define (id [a : arena.Arena]) : arena.Arena
  a)

(define (forward [a : arena.Arena]) : arena.Arena
  (id a))

(define (main) : i64
  42)