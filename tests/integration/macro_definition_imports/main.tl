(import provider)
(import dep)

(define (main) : i64
  (+
    (provider.from-full-path)
    (+
      (provider.from-alias)
      (+ (provider.from-own-module) (provider.from-splice (dep.answer))))))