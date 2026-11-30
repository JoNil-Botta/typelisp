;; #8173 twin of `arena_bare_param_branded_caller_reject`: an unannotated,
;; branded owner passed to a helper with a bare arena parameter. The helper's
;; allocation stays inside the call and its result holds none of it, so the
;; caller may destroy the arena and use the result.
(import stdlib.arena)
(import stdlib.string)

(define (measure [a : arena.Arena]) : i64
  (let
    [s : String (in-arena a (string.append "forty" "-two!"))]
    (string.string-length (& s))))

(define (main) : i64
  (let
    [o (arena.make)]
    [n : i64 (measure o)]
    (arena.destroy-safe! o)
    (+ n 32)))