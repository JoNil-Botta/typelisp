;; A region String must not be stored into a mutex through replace!.
(import stdlib.sync)
(import stdlib.arena)
(import stdlib.string)
(import (sync.mutex String) as text)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (text.create (in-arena owner (string.append "one" "!")))
      [(CreateErr _) 1]
      [(CreateOk mutex-owned)
        (with
          ([mutex mutex-owned text.release])
          (with
            ([guard (text.lock (& mutex)) text.unlock])
            (with-arena
              r
              (let
                [old : String (text.replace! guard (string.int->string 55555))]
                0))))])))