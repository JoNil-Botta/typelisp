;; An alias in the unprocessed suffix is visible in the reflection map, but
;; cannot prove a generated import repeats a committed layout binding.
(cfg alias-before (import compile_profile_ctfe_splice_delta_dep as dep))

(defmacro (emit-envelope) : Decls
  `(begin
    (import compile_profile_ctfe_splice_delta_dep as dep)
    (defstruct Envelope
      (item dep.FileDelta))))

(emit-envelope)

(cfg alias-after (import compile_profile_ctfe_splice_delta_dep as dep))

(define (main) : i64
  42)