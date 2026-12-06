;; A safe cancellation callback passed to `materialize-into` runs inside the
;; materializer's scratch scopes. Growing a global from it would retain
;; scratch storage past each reset.
(import git_checkout_materialize_core as stage)
(import git_checkout_materialize_tests as suite)
(import git_checkout_plan_core as plan)
(import stdlib.fs_rooted as rooted)
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define polls : ivec.Vec
  (ivec.new))

(define (record-poll!) : bool
  (ivec.push-ref! (&mut polls) 1)
  false)

(define (main) : i64
  (let
    [checked : plan.Plan (suite.fixture-plan suite.record-lookup false)]
    (with
      ([root
          (rooted.open-root "." rooted.never-cancelled)
          rooted.drop-directory])
      (match (stage.materialize-into
        (& checked)
        (& root)
        suite.record-lookup
        record-poll!
        (stage.Options false))
        [(Ok _) 0]
        [(Err _) 1]))))