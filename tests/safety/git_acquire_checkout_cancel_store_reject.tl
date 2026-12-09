;; A safe cancellation callback passed to `fetch-checkout!` runs inside the
;; checkout's scratch scopes. Growing a global from it would retain scratch
;; storage past each reset.
(import git_acquire_core as acquire)
(import git_checkout_materialize_core as materialize)
(import git_checkout_plan_core as plan)
(import stdlib.fs_rooted as rooted)
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define polls : ivec.Vec
  (ivec.new))

(define (record-poll!) : bool
  (ivec.push-ref! (&mut polls) 1)
  false)

(define (ignore [event : acquire.Event]) : unit
  unit)

(define (stage [source : acquire.Verified]) : i64
  (with
    ([root (rooted.open-root "." rooted.never-cancelled) rooted.drop-directory])
    (match (acquire.fetch-checkout!
      (Ok source)
      (acquire.new-report)
      (plan.v1-limits)
      (materialize.Options false)
      (& root)
      record-poll!
      ignore)
      [(Ok _) 0]
      [(Err _) 1])))

(define (main) : i64
  0)