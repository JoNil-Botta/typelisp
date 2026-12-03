(import git_checkout_collision_core as collision)

(define (main) : i64
  (match (collision.git-collision-new
    (collision.GitCollisionLimits 1 0 0 0 4096 0))
    [(Err _) 1]
    [(Ok builder)
      (let
        [parent : collision.GitCollisionParent
          (collision.git-collision-root (& builder))]
        (set! parent.node 1)
        0)]))