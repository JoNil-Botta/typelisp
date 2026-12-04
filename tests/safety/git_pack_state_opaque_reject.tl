(import git_pack_core as pack)

(define (subvert [reader : (&mut reader pack.GitPackReader)]) : unit
  (set! reader.state.raw 0))

(define (main) : i64
  42)