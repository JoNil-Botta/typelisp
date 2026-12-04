(import git_pack_core as pack)

(define (subvert [store : (&mut store pack.GitPackStore)]) : unit
  (set! (array-ref store.ids 0) 0))

(define (main) : i64
  42)