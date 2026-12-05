(import stdlib.json)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.string)

;; Each process runs one parse batch and one render batch on the same document.
(define (main) : i64
  (let
    [wire "{\"number\":-7,\"flags\":[true,false],\"samples\":[11,19]}"]
    [rounds : i64 256]
    [i : i64 0]
    [bytes : i64 0]
    [doc
      (match (json.parse (& wire))
        [(OkJson value) value]
        [(ErrJson _) (return 1)])]
    (profile.alloc-reset-peak)
    (let
      [live (profile.alloc-live)]
      [start (profile.alloc-total)]
      [tick (profile.now-ticks)]
      (while (< i rounds)
        (match (json.parse (& wire))
          [(OkJson value)
            (match value
              [(JsonObject _) unit]
              [_ (return 2)])]
          [(ErrJson _) (return 3)])
        (+= i 1))
      (let
        [elapsed (- (profile.now-ticks) tick)]
        [allocated (- (profile.alloc-total) start)]
        [peak (- (profile.alloc-peak) live)]
        (io.print
          "parse {} {} {} {} {}\n"
          rounds
          (string-length wire)
          elapsed
          allocated
          peak)))
    (set! i 0)
    (profile.alloc-reset-peak)
    (let
      [live (profile.alloc-live)]
      [start (profile.alloc-total)]
      [tick (profile.now-ticks)]
      (while (< i rounds)
        (let
          [output (json.stringify-ref (& doc))]
          (unless (string.eq output wire) (return 4))
          (+= bytes (string-length output)))
        (+= i 1))
      (let
        [elapsed (- (profile.now-ticks) tick)]
        [allocated (- (profile.alloc-total) start)]
        [peak (- (profile.alloc-peak) live)]
        (io.print "render {} {} {} {} {}\n" rounds bytes elapsed allocated peak)))
    (io.print "ticks-per-second {}\n" (profile.ticks-per-second))
    0))