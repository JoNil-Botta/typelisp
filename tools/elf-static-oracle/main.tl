(import linker_elf_static as linker)
(import stdlib.io)

(define (main) : i64
  (match (linker.link (io.arg 1) (io.arg 2) (io.arg 3))
    [(Ok) 0]
    [(Err e)
      (io.eprint "{}\n" e)
      1]))