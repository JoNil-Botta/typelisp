;; #10929: (in-arena s ...) inside (with-escape s ...) stored to an outer struct field must be rejected (E0205).
(import stdlib.arena)
(import stdlib.string)

(defstruct Named
  (:lifetimes owner)
  (name (in owner String)))

(define (main) : i64
  (let
    [s (arena.make)]
    [holder (Named (in-arena s (string.append "in" "it")))]
    (with-escape
      s
      (set! holder.name (in-arena s (string.int->string 123456789)))
      0)
    (string.string-length (& holder.name))))