(import stdlib.sync)
(import stdlib.string)
(import (sync.mutex i64) as numbers)

(defstruct Message
  (text String)
  (number i64))

(define (apply-number [store : (-> i64 bool)] [number : i64]) : bool
  (store number))

(define (main) : i64
  (let
    [message : Message (Message (string.append "default" "-arena") 42)]
    (if (apply-number numbers.create-initial-ok? message.number)
      42
      1)))