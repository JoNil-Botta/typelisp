(import stdlib.format)

(defstruct Child
  (value i64))

(defstruct Parent
  (child Child))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Parent
  [parent : (& Parent)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (let
    [builder (format.debug-list sink context)]
    (format.debug-list-entry! (&mut builder) parent.child)
    (format.debug-list-finish builder)))

(define (main) : i64
  (format.format "{:?}" (Parent (Child 1)))
  0)