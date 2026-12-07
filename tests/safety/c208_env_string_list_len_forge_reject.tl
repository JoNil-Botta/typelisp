;; #10957: `env.EnvStringList.len` is opaque. `string-list-cons` moves `len`
;; entries out of the backing array through raw pointers, so a forged `len`
;; would read a neighbouring allocation.
(import stdlib.env)

(define (main) : i64
  (let
    [small : env.EnvStringList
      (env.string-list-cons "A=1" (env.string-list-empty))]
    (set! small.len 4)
    (env.string-list-count (& (env.string-list-cons "X=0" small)))))