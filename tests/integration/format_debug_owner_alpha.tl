(import stdlib.format)

(defstruct Item
  (name String)
  (value i64))

(defstruct Other
  (value i64))

(define debug-calls : i64
  0)

(define (to-string [_item : (& Item)]) : String
  "item-display")

(define (debug
  [item : (& Item)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (set! debug-calls (+ debug-calls 1))
  (let
    [builder (format.debug-struct sink context "Item")]
    (format.debug-struct-field! (&mut builder) "name" item.name)
    (format.debug-struct-field! (&mut builder) "value" item.value)
    (format.debug-struct-finish builder)))

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Other
  [other : (& Other)]
  [sink : (&mut sink format.Formatter)]
  [context : format.DebugContext]) : format.FormatResult
  (format.debug-child! sink context other.value)
  (format.formatter-result sink))

(defstruct SavedPlan
  (:lifetimes item)
  (plan
    (Tuple
      (-> format.Formatter (& capture (Tuple (& item Item))) format.Formatter)
      (Tuple (& item Item)))))

(define (retain-item [item : (& item Item)]) : (Tuple
    (-> format.Formatter (& capture (Tuple (& item Item))) format.Formatter)
    (Tuple (& item Item)))
  (format.args "{:#X?}" item))

(define (replay-item
  [plan
    : (Tuple
      (-> format.Formatter (& capture (Tuple (& item Item))) format.Formatter)
      (Tuple (& item Item)))]) : String
  (format.format plan))