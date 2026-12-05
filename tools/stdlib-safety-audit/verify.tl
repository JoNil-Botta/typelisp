(import cost)
(import table)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as index)
(import (vector.vector String) as strings)

(define (reject [why : String] [item : (& item str)]) : never
  (io.eprint "proof-ledger: {}: {}\n" why item)
  (io.panic "invalid ledger input"))

(define (add! [map : (&mut map index.Map)] [key : (& key str)] [value : i64]) : unit
  (when (>= (table.lookup map key) 0) (reject "duplicate ID" key))
  (index.insert-ref! map (string.copy key) value))

(define (col [fields : (& f strings.Vec)] [i : i64]) : String
  (strings.get fields i ""))

(define (checked-fields [line : (& line str)] [width : i64]) : strings.Vec
  (let
    [fields (table.fields line)]
    (unless (= (strings.len (& fields)) width) (reject "wrong TSV width" line))
    (for [i (iterator.range 0 width)]
      (when (string.eq (col (& fields) i) "") (reject "empty field" line)))
    fields))

(define (risk? [risk : (& risk str)]) : bool
  (or
    (string.eq risk "memory-validity")
    (string.eq risk "lifetime-ownership")
    (string.eq risk "aliasing")
    (string.eq risk "data-race-ordering")
    (string.eq risk "abi-callback")
    (string.eq risk "resource-state")
    (string.eq risk "untrusted-input")))

;; Check every distinct observation of a reviewed owner in the profile union.
(define (check-identity
  [owner : (& owner str)]
  [fact : (& f strings.Vec)]
  [pins : (& p index.Map)]
  [identities : (& identities strings.Vec)]) : unit
  (let
    [pin (table.lookup pins owner)]
    [generator (col fact 7)]
    [item (col fact 8)]
    [specialization (col fact 9)]
    (cond
      [(and
          (string.eq (& generator) "-")
          (string.eq (& item) "-")
          (string.eq (& specialization) "-"))
        (when (>= pin 0) (reject "expected generated declaration" owner))]
      [(< pin 0) (reject "missing reviewed generated identity" owner)]
      [else
        (let
          [observed
            (cat.str-cat
              (string.copy owner)
              "\t"
              generator
              "\t"
              item
              "\t"
              specialization)]
          (unless
            (string.eq (& observed) (col identities pin))
            (reject "generated identity differs from review" owner)))])))

(define (verify
  [facts : (& facts strings.Vec)]
  [rows : (& rows strings.Vec)]
  [evidence : (& evidence strings.Vec)]
  [issues : (& issues strings.Vec)]
  [identities : (& identities strings.Vec)]) : unit
  (let
    [declaration-lines (strings.new)]
    [decls (index.with-capacity 128)]
    [owners (index.with-capacity 32)]
    [pins (index.with-capacity 32)]
    [unknown (index.with-capacity 32)]
    [risks (index.with-capacity 32)]
    [gaps (index.with-capacity 32)]
    [has-risk (__tl_make-array bool (strings.len rows))]
    [blocked (__tl_make-array bool (strings.len rows))]
    (for [i (iterator.range 0 (strings.len issues))]
      (cost.charge!)
      (let
        [issue (col issues i)]
        (add! (&mut gaps) (& issue) i)))
    (for [i (iterator.range 0 (strings.len facts))]
      (cost.charge!)
      (let
        [line (col facts i)]
        [f (table.fields (& line))]
        (cond
          [(string.eq (col (& f) 0) "decl")
            (strings.push-ref! (&mut declaration-lines) line)
            (let
              [owner (col (& f) 1)]
              [prior (table.lookup (& decls) (& owner))]
              [effect : i64
                (if (string.eq (col (& f) 6) "unsafe")
                  2
                  1)]
              (index.insert-ref!
                (&mut decls)
                owner
                (if (< prior 0)
                  effect
                  (bit-or prior effect))))]
          [(string.eq (col (& f) 0) "blocked-call-closure")
            (index.insert-ref! (&mut unknown) (col (& f) 1) i)]
          [else unit])))
    (for [i (iterator.range 0 (strings.len rows))]
      (cost.charge!)
      (let
        [line (col rows i)]
        [f (checked-fields (& line) 7)]
        [owner (col (& f) 0)]
        [class (col (& f) 1)]
        [status (col (& f) 2)]
        [issue (col (& f) 6)]
        [d (table.lookup (& decls) (& owner))]
        (when (< d 0) (reject "unknown proof owner" (& owner)))
        (add! (&mut owners) (& owner) i)
        (unless
          (or
            (and (string.eq (& class) "safe-wrapper") (= d 1))
            (and (string.eq (& class) "unsafe-public-api") (= d 2)))
          (reject "class disagrees with checked declaration" (& owner)))
        (set! (array-ref blocked i) (string.eq (& status) "blocked"))
        (if (array-ref blocked i)
          (when
            (< (table.lookup (& gaps) (& issue)) 0)
            (reject "missing open-gap snapshot entry" (& issue)))
          (begin
            (when
              (>= (table.lookup (& unknown) (& owner)) 0)
              (reject "blocked call closure" (& owner)))
            (unless
              (and (string.eq (& status) "submitted") (string.eq (& issue) "-"))
              (reject "invalid proof disposition" (& owner)))
            (when
              (or
                (string.eq (col (& f) 3) "-")
                (string.eq (col (& f) 4) "-")
                (and
                  (string.eq (& class) "unsafe-public-api")
                  (string.eq (col (& f) 5) "-")))
              (reject "missing contract" (& owner)))))
        (io.print "proof\t{}\n" line)))
    (for [i (iterator.range 0 (strings.len identities))]
      (cost.charge!)
      (let
        [line (col identities i)]
        [f (checked-fields (& line) 4)]
        [owner (col (& f) 0)]
        (when
          (< (table.lookup (& owners) (& owner)) 0)
          (reject "identity without proof owner" (& owner)))
        (add! (&mut pins) (& owner) i)))
    (for [i (iterator.range 0 (strings.len evidence))]
      (cost.charge!)
      (let
        [line (col evidence i)]
        [f (checked-fields (& line) 4)]
        [owner (col (& f) 0)]
        [risk (col (& f) 1)]
        [row (table.lookup (& owners) (& owner))]
        (when (< row 0) (reject "evidence without proof owner" (& owner)))
        (unless (risk? (& risk)) (reject "unknown risk" (& risk)))
        (when
          (and
            (not (string.eq (col (& f) 2) "-"))
            (string.eq (col (& f) 2) (col (& f) 3)))
          (reject "opposing claims require distinct witnesses" (& owner)))
        (add!
          (&mut risks)
          (& (cat.str-cat (string.copy (& owner)) "\t" risk))
          i)
        (set! (array-ref has-risk row) true)
        (for [j (iterator.range 2 4)]
          (when
            (and (string.eq (col (& f) j) "-") (not (array-ref blocked row)))
            (reject
              "submitted risk lacks positive or adversarial evidence"
              (& owner))))
        (io.print "evidence\t{}\n" line)))
    (for [i (iterator.range 0 (strings.len rows))]
      (cost.charge!)
      (unless
        (array-ref has-risk i)
        (reject "proof has no risk record" (& (col rows i)))))
    ;; Preserve every declaration observation for the identity check.
    (for [i (iterator.range 0 (strings.len (& declaration-lines)))]
      (cost.charge!)
      (let
        [line (col (& declaration-lines) i)]
        [f (table.fields (& line))]
        [owner (col (& f) 1)]
        (if (< (table.lookup (& owners) (& owner)) 0)
          (io.print "coverage\t{}\tunreviewed\n" owner)
          (check-identity (& owner) (& f) (& pins) identities))))))

(define (main) : i64
  (cost.start! 131072)
  (unless
    (= (io.arg-count) 6)
    (io.panic "usage: verify FACTS ROWS EVIDENCE OPEN-GAPS IDENTITIES"))
  (let
    [facts (table.lines (io.arg 1))]
    [rows (table.lines (io.arg 2))]
    [evidence (table.lines (io.arg 3))]
    [issues (table.lines (io.arg 4))]
    [identities (table.lines (io.arg 5))]
    (verify (& facts) (& rows) (& evidence) (& issues) (& identities))
    (cost.report "verify" (* 80 1048576))
    0))