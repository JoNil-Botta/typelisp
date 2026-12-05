;; Cleanup-owning vector specializations of element types declared outside the
;; entry module must call that module's cleanup function (#7729).
(import stdlib.vector)
(import owner_a)
(import owner_b)
(import owner_left)
(import owner_right)
(import (vector.vector owner_left.Token core) as left_vec)
(import (vector.vector owner_right.Token core) as right_vec)

(define (main) : i64
  (begin
    (with
      ([tokens (left_vec.new) left_vec.cleanup-vec])
      (left_vec.push-ref! (&mut tokens) (owner_left.Token 1)))
    (with
      ([tokens (right_vec.new) right_vec.cleanup-vec])
      (right_vec.push-ref! (&mut tokens) (owner_right.Token 1)))
    (if (and
      (= (owner_a.run) 4)
      (= (owner_left.run) 2)
      (= (owner_right.run) 20))
      42
      1)))