;; A forged raw Thread cannot be laundered into a typed handle: the handle
;; holds only a registry token, which join checks before any native access.
(import stdlib.thread)

(define (main) : i64
  (match (thread.join-string (thread.ThreadString (thread.Thread 0 0 0 "") 999))
    [(thread.ThreadStringJoinOk _) 0]
    [(thread.ThreadStringJoinErr _) 1]))