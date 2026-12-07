;; A safe lookup callback passed to `materialize-into` runs inside the
;; materializer's scratch scopes. Growing a global from it would retain
;; scratch storage past each reset.
(import git_checkout_materialize_core as stage)
(import git_checkout_materialize_tests as suite)
(import git_checkout_plan_core as plan)
(import stdlib.fs_rooted as rooted)
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define sizes : ivec.Vec
  (ivec.new))

(define (record-lookup [hex : String] [ceiling : i64]) : plan.SourceResult
  (ivec.push-ref! (&mut sizes) ceiling)
  (suite.record-lookup hex ceiling))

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
        record-lookup
        rooted.never-cancelled
        (stage.Options false))
        [(Ok _) 0]
        [(Err _) 1]))))