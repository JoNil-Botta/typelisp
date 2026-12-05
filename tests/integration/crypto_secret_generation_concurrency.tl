(import stdlib.byte_buf as buf)
(import stdlib.crypto_secret as secret)
(import stdlib.thread)

(define iterations : i64
  1024)
(define ready : i64
  0)
(define tickets : (Array i64 4096)
  (make-array i64 4096))

;: Starting at -1, the two participants must consume exactly -1 and 1..4095.
;: A second claim for any ticket fails even if the owner itself still works.
(define (claim-ticket [ticket : i64]) : bool
  (let
    [slot : i64
      (if (= ticket -1)
        0
        ticket)]
    (and
      (not (= ticket 0))
      (>= slot 0)
      (< slot (length tickets))
      (unsafe
        (= (atomic-fetch-add! (ptr-addr-of (array-ref tickets slot)) 1) 0)))))

;: Check the entire retained 16-byte allocation.
(define (bytes-equal? [data : (Ptr u8)] [expected : u8]) : bool
  (let
    [index : i64 0]
    (while (< index 16)
      (when
        (not
          (=
            (unsafe
              (ptr-read (ptr-offset data index)))
            expected))
        (return false))
      (set! index (+ index 1)))
    true))

(define (allocation-and-transfer? [material : (& bytes)] [expected : u8]) : bool
  (match (secret.fixed-from-bytes (secret.Secret16) material)
    [(SecretFixedErr _) false]
    [(SecretFixedOk source)
      (let
        [old : secret.SecretHandle source.handle]
        [allocated? : bool (claim-ticket old.generation)]
        (match (unsafe
          (secret.transfer-fixed source (secret.Secret16)))
          [(SecretNominalErr _) false]
          [(SecretNominalOk owner)
            (let
              [handle : secret.SecretNominalHandle owner.handle]
              [transferred? : bool (claim-ticket handle.generation)]
              [stale : secret.SecretFixed
                (unsafe
                  (secret.SecretFixed old))]
              [stale? : bool (= (secret.fixed-length (& stale)) 0)]
              (secret.close-fixed stale)
              (let
                [usable? : bool
                  (match (unsafe
                    (secret.nominal-read-pointer (& owner) 0 16))
                    [(SecretReadOk data) (bytes-equal? data expected)]
                    [_ false])]
                (secret.close-nominal owner)
                (and
                  allocated?
                  transferred?
                  stale?
                  usable?
                  (match (unsafe
                    (secret.nominal-handle-read-pointer (& handle) 0 16))
                    [(SecretReadErr (SecretClosed)) true]
                    [_ false])
                  ; Storage stays in this worker's arena until it returns.
                  (unsafe
                    (bytes-equal?
                      (ptr-cast (secret.storage-data old.storage) : (Ptr u8))
                      (cast 0 : u8))))))]))]))

(define (exercise [lane : i64]) : i64
  (let
    [material : String
      (if (= lane 0)
        "AAAAAAAAAAAAAAAA"
        "BBBBBBBBBBBBBBBB")]
    [expected : u8
      (cast
        (if (= lane 0)
          65
          66)
        : u8)]
    [index : i64 0]
    (unsafe
      (let
        [arrival : i64 (atomic-fetch-add! (ptr-addr-of ready) 1)]
        (if (> arrival 1)
          (return 1)
          (while (< (atomic-load (ptr-addr-of ready)) 2)
            unit))))
    (while (< index iterations)
      (when
        (not
          (allocation-and-transfer? (buf.str-as-bytes (& material)) expected))
        (return 2))
      (set! index (+ index 1)))
    0))

(define (main) : i64
  (unsafe
    ; This isolated process has no live owners. Set up wrap before spawning.
    (let
      [counter : (MutPtr i64) (ptr-addr-of secret.secret-generation)]
      (when (not (= (atomic-load counter) 1)) (return 3))
      (atomic-store! counter -1)))
  (match (unsafe
    (thread.spawn exercise 1))
    [(ThreadSpawnErr _) 4]
    [(ThreadSpawnOk worker)
      (let
        [local : i64 (exercise 0)]
        (match (unsafe
          (thread.join worker))
          [(ThreadJoinErr _) 5]
          [(ThreadJoinOk remote)
            (cond
              [(not (= local 0)) 6]
              [(not (= remote 0)) 7]
              [(not
                  (unsafe
                    (=
                      (atomic-load (ptr-addr-of secret.secret-generation))
                      (length tickets))))
                8]
              [else 42])]))]))