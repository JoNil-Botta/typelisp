;; A mutex cannot hold a struct whose nested field is a closure.
(import stdlib.arena)
(import stdlib.sync)
(import stdlib.string)

(defstruct In
  (f (-> i64)))

(defstruct Out
  (i In))

(import (sync.mutex Out) as pc)

(define (main) : i64
  42)