;; #9256: an `:invalidate` call passes `text`, allocated in the arena the call
;; ends, under `s`, which outlives the call; the result `(& s str)` would carry
;; it. The ownership graph rejects the argument by the arena it holds, even
;; though the result is discarded and never read.
(import stdlib.arena)
(import stdlib.string)

(define (release-with
  [owner : (arena.Arena r) (:invalidate r)]
  [text : (& s str)]) : (& s str)
  (begin
    (arena.destroy-safe! owner)
    text))

(define (main) : i64
  (let
    [owner (arena.make)]
    [text (in-arena owner (string.append "owned" "-text"))]
    ; Must fail: `text` holds `owner`, which the call destroys.
    (release-with owner (& text))
    0))