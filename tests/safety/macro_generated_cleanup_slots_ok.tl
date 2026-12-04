;; A macro-generated cleanup-aware slot record (owned process and harness
;; channel handles plus a field cleanup hook named by the template) stored in a
;; bounded slot array typechecks instead of aborting in intern-str (#10520).
(import stdlib.process)
(import stdlib.process_harness as harness)

(define released : i64
  0)

(define (release-index [index : i64]) : unit
  (set! released (+ released index)))

(defmacro (gen-job-slots) : Decls
  `(begin
    (defstruct JobSlot
      (:cleanup close-job-slot)
      (child process.ProcessChild (:owned))
      (channel harness.ParentChannel (:owned))
      (index i64 (:cleanup release-index)))
    (defenum SlotState
      (:cleanup close-slot-state)
      (Running JobSlot (:owned))
      (Reserved i64 (:cleanup release-index))
      (Empty))
    (defstruct JobSlots
      (:cleanup close-job-slots)
      (slots (Array SlotState 4) (:cleanup release-slots)))))

(gen-job-slots)

(define (release-slots [slots : (Array SlotState 4)]) : unit
  (for [state slots]
    (close-slot-state state)))

(define (main) : i64
  (let
    [slot : SlotState (Reserved 42)]
    (close-slot-state slot))
  released)