(import stdlib.net.resolver_iphelper_windows as helper)

;; Saving and later restoring a cold slot would replace the process-lifetime winner.
(define (main) : i64
  (let
    [saved helper.published]
    (set! helper.published saved)
    0))