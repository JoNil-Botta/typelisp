;; A safe planning lookup runs inside the planner's scratch scopes.
;; Growing a global from it would retain scratch storage past each reset.
(import git_checkout_plan_core as plan)
(import git_checkout_plan_tests as fx)
(import git_object_core as git)
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define ceilings : ivec.Vec
  (ivec.new))

(define (main) : i64
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [records : (__tl_dyn-array fx.FixtureObject) (fx.fixture format 1)]
    [digest : (-> String String) (fx.fixture-digest format 1)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fx.fixture-lookup format 1)]
    [base : fx.Source (fx.fixture-source lookup digest)]
    [commit : git.GitVerifiedCommit
      (fx.resolve (& (array-ref records 0).id) lookup digest)]
    (match (plan.build-plan
      (& commit)
      (plan.v1-limits)
      (lambda ([hex : String] [ceiling : i64]) : plan.SourceResult
        (ivec.push-ref! (&mut ceilings) ceiling)
        (base.lookup hex ceiling))
      digest)
      [(Ok _) 0]
      [(Err _) 1])))