(import stdlib.sync)
(import stdlib.concurrency_registry as registry)
(import stdlib.arena)
(import stdlib.string)

(defstruct Sample
  (:repr c)
  (tag u8)
  (value i64 (:align 8)))

(defenum Message
  (Data Sample)
  (End))

(import (sync.channel Sample) as samples)
(import (sync.channel Message) as messages)
(import (sync.channel (Array i64 3)) as triples)
(import (sync.channel String) as texts)
(import (sync.channel i64) as numbers)
(import (sync.channel u64) as unsigned)

(define (test-layout) : bool
  (match (samples.create 2)
    [(CreateErr _) false]
    [(CreateOk ch-owned)
      (with
        ([ch ch-owned samples.release])
        (let
          [sent-a (samples.send (& ch) (Sample (cast 7 : u8) 314))]
          [sent-b (samples.send (& ch) (Sample (cast 9 : u8) 159))]
          [a
            (match (samples.recv (& ch))
              [(RecvOk first)
                (and (= first.tag (cast 7 : u8)) (= first.value 314))]
              [_ false])]
          [b
            (match (samples.recv (& ch))
              [(RecvOk second)
                (and (= second.tag (cast 9 : u8)) (= second.value 159))]
              [_ false])]
          (and
            (samples.close (& ch))
            (match sent-a
              [(SendOk) true]
              [_ false])
            (match sent-b
              [(SendOk) true]
              [_ false])
            a
            b)))]))

(define (test-enum) : bool
  (match (messages.create 1)
    [(CreateErr _) false]
    [(CreateOk ch-owned)
      (with
        ([ch ch-owned messages.release])
        (match (messages.send (& ch) (Data (Sample (cast 7 : u8) 314)))
          [(SendOk)
            (match (messages.recv (& ch))
              [(RecvOk (Data sample))
                (and (messages.close (& ch)) (= sample.value 314))]
              [_ false])]
          [_ false]))]))

(define (test-array) : bool
  (match (triples.create 1)
    [(CreateErr _) false]
    [(CreateOk ch-owned)
      (with
        ([ch ch-owned triples.release])
        (match (triples.send (& ch) (array 12 34 56))
          [(SendOk)
            (match (triples.recv (& ch))
              [(RecvOk items)
                (and
                  (triples.close (& ch))
                  (= (array-ref items 0) 12)
                  (= (array-ref items 1) 34)
                  (= (array-ref items 2) 56))]
              [_ false])]
          [_ false]))]))

(define (test-queued-text) : bool
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (texts.create 2)
      [(CreateErr _) false]
      [(CreateOk ch-owned)
        (with
          ([ch ch-owned texts.release])
          (match (texts.send (& ch) (in-arena owner (string.int->string 314)))
            [(SendOk)
              (match (texts.send
                (& ch)
                (in-arena owner (string.int->string 159)))
                [(SendOk)
                  (match (texts.recv (& ch))
                    [(RecvOk message)
                      (and (string.eq message "314") (texts.close (& ch)))]
                    [_ false])]
                [_ false])]
            [_ false]))])))

(define (test-identity) : bool
  (match (numbers.create 1)
    [(CreateErr _) false]
    [(CreateOk ch)
      (with
        ([held ch numbers.release])
        (let
          [words : (__tl_dyn-array i64) (__tl_make-array i64 2)]
          [stored : bool
            (unsafe
              (numbers.store-raw! (& held) (&mut words) 0))]
          [wrong : bool
            (match (unsafe
              (unsigned.load-raw (& words) 0))
              [(ShareErr) true]
              [(Shared unexpected)
                (unsigned.release unexpected)
                false])]
          (match (unsafe
            (numbers.load-raw (& words) 0))
            [(ShareErr) false]
            [(Shared duplicate)
              (with
                ([alias duplicate numbers.release])
                (and
                  stored
                  wrong
                  (numbers.close (& held))
                  (not (numbers.close (& alias)))
                  (match (numbers.send (& alias) 1)
                    [(SendErr _ _) true]
                    [_ false])
                  (match (numbers.recv (& alias))
                    [(RecvErr _) true]
                    [_ false])
                  (match (unsafe
                    (numbers.load-raw (& words) 0))
                    [(ShareErr) true]
                    [(Shared unexpected)
                      (numbers.release unexpected)
                      false])))])))]))

(define (main) : i64
  (cond
    [(not (test-layout)) 1]
    [(not (test-enum)) 2]
    [(not (test-array)) 3]
    [(not (test-queued-text)) 4]
    [(not (test-identity)) 5]
    [else
      (let
        [stats (registry.concurrency-stats)]
        (if (and
          (= stats.active-leases 0)
          (= stats.live-resources 0)
          (= stats.live-authorities 0))
          42
          6))]))