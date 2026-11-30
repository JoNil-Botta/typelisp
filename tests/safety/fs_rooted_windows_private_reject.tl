(import stdlib.fs_rooted_windows as rooted)

(define (extract [file : (& rooted.File)]) : unit
  file.state
  unit)

(define (main) : i64
  0)