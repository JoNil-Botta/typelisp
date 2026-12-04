(import stdlib.debug)
(import stdlib.format)
(import stdlib.str_cat)
(import stdlib.string)

(defstruct Node
  (value i64))

(defstruct Link
  (:lifetimes a)
  (node (& a Node)))

(import (stdlib.debug.derive (type (Link n))) as registered)

(define visits : i64
  0)

;; The temporary Link points back to the same Node. Its structural writer
;; and this hook both continue from the supplied child context.
;; lint-allow: function-name-case -- the hook name includes its nominal type.
(define (debug-Node
  [node : (& n Node)]
  [sink : (&mut s format.Formatter)]
  [ctx : format.DebugContext]) : format.FormatResult
  (+= visits 1)
  (let
    [next : (Link n) (Link node)]
    (format.debug-child! sink ctx next))
  (format.formatter-result sink))

(define (expected [n : i64]) : String
  (if (= n 0)
    "..."
    (str_cat.str-cat "Link { node: " (expected (- n 1)) " }")))

(define (main) : i64
  (let
    [node (Node 1)]
    [text (format.format "{:?}" node)]
    (if (and (= visits 22) (string.eq text (expected 22)))
      42
      1)))