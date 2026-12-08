;; #7063 adversarial stdlib: send and recv through a shared channel after close fail cleanly.
(import stdlib.sync)
(import (sync.channel i64) as chi)
(import (sync.channel String) as chs)
(import (sync.mutex i64) as mi)

(define (main) : i64
  (match (chi.create 2)
    [(chi.CreateOk o)
      (with
        ([ch o chi.release])
        (match (chi.share (& ch))
          [(chi.Shared oo)
            (with
              ([other oo chi.release])
              (chi.close (& ch))
              (+
                (match (chi.send (& other) 7)
                  [(chi.SendOk) 100]
                  [(chi.SendErr e v) 21]
                  [_ 100])
                (match (chi.recv (& other))
                  [(chi.RecvOk v) 100]
                  [(chi.RecvErr e) 21]
                  [_ 100])))]
          [(chi.ShareErr) 3]))]
    [(chi.CreateErr e) 4]))