;; Dead frame stores for one accepted, rebased function at a time. The record
;; producer supplies only surviving effects, in order. A read anywhere keeps
;; every store to an overlapping slot, independent of control flow.
(import compiler_backend_state as be_state)
(import stdlib.iterator)
(import stdlib.vector)

(defstruct Store
  (index i64)
  (offset i64))

(defstruct Read
  (lo i64)
  (hi i64))

(import (vector.vector Store core) as stores)
(import (vector.vector Read core) as reads)
(import (vector.vector i64 core) as offsets)

;; The walk owns these vectors until batch rewind. Store indices survive growth
;; of the record and live arrays. The reusable coverage table belongs to the
;; stream's lazy-table arena and never points back into batch storage.
(defstruct Facts
  (stream-address i64)
  (cursor i64)
  ;; A rejected region still owns all labels through the next boundary.
  (matched bool)
  (active bool)
  (win64 bool)
  (tail bool)
  (delta i64)
  (lo i64)
  (hi i64)
  (em-lo i64)
  (em-hi i64)
  (wlo i64)
  (whi i64)
  (bitmap bool)
  (bits (__tl_dyn-array i64))
  (watermark i64)
  (stores stores.Vec)
  (reads reads.Vec)
  (addresses offsets.Vec)
  ;; Additional displacements from a multi-reference instruction. Its width
  ;; becomes known only after the producer has seen every operand.
  (extra offsets.Vec))

(define (new [stream-address : i64] [cursor : i64]) : Facts
  (Facts
    stream-address
    cursor
    false
    false
    false
    false
    0
    0
    0
    0
    0
    0
    0
    false
    (__tl_make-array i64 0)
    0
    (stores.new)
    (reads.new)
    (offsets.new)
    (offsets.new)))

;; One bit per byte, including unaligned and wide reads. Above this limit
;; retain exact read intervals and the conservative address watermark.
(define max-words : i64
  4096)

(define (coverage-ensure!
  [backend-state : be_state.CompilerBackendState]
  [stream : be_state.CompilerBackendStreamState]
  [required : i64]) : bool
  (when (> required max-words) (return false))
  (unsafe
    (let
      [data (be_state.compiler-backend-stream-state-ptr stream)]
      [cap (array-length (deref data).sweep-coverage-bits)]
      (when
        (< cap required)
        (when (= cap 0) (set! cap 64))
        (while (< cap required)
          (set! cap (* cap 2)))
        (in-arena
          (be_state.compiler-backend-state-lazy-table-arena-ensure!
            backend-state)
          (set! (deref data).sweep-coverage-bits (__tl_make-array i64 cap))))
      true)))

;; Called only for an exact match with the next committed symbol. Consume it
;; even if there are no stores or a later effect disqualifies this function.
(define (begin!
  [f : (&mut Facts)]
  [backend-state : be_state.CompilerBackendState]) : unit
  (unsafe
    (let
      [data
        (be_state.compiler-backend-stream-state-view
          (be_state.CompilerBackendStreamState f.stream-address))]
      [i f.cursor]
      (+= f.cursor 1)
      (set! f.matched true)
      (set! f.tail false)
      (set! f.win64 (= (array-ref (deref data).sweep-win64-arr i) 1))
      (set! f.delta (- 0 (array-ref (deref data).sweep-disp-arr i)))
      (set! f.lo (array-ref (deref data).sweep-lo-arr i))
      (set! f.hi (array-ref (deref data).sweep-hi-arr i))
      (set! f.em-lo (array-ref (deref data).sweep-em-lo-arr i))
      (set! f.em-hi (array-ref (deref data).sweep-em-hi-arr i))))
  (set! f.active (or (<= f.lo f.hi) (<= f.em-lo f.em-hi)))
  (unless f.active (return unit))
  (set! f.stores.len 0)
  (set! f.reads.len 0)
  (set! f.addresses.len 0)
  (set! f.extra.len 0)
  (set! f.watermark 4611686018427387904)
  ;; Both windows bound slot starts. The last slot occupies eight bytes.
  (set!
    f.wlo
    (if (and (<= f.em-lo f.em-hi) (< f.em-lo f.lo))
      f.em-lo
      f.lo))
  (set!
    f.whi
    (+
      (if (> f.hi f.em-hi)
        f.hi
        f.em-hi)
      8))
  (let
    [words (/ (+ (- f.whi f.wlo) 63) 64)]
    (set!
      f.bitmap
      (coverage-ensure!
        backend-state
        (be_state.CompilerBackendStreamState f.stream-address)
        words))
    (when
      f.bitmap
      (unsafe
        (set!
          f.bits
          (deref
            (be_state.compiler-backend-stream-state-view
              (be_state.CompilerBackendStreamState f.stream-address))).sweep-coverage-bits))
      (for [w (iterator.range 0 words)]
        (set! (array-ref f.bits w) 0)))))

(define (mark! [f : (&mut Facts)] [lo : i64] [hi : i64]) : unit
  (let
    [a
      (if (> lo f.wlo)
        lo
        f.wlo)]
    [b
      (if (< hi f.whi)
        hi
        f.whi)]
    (when (>= a b) (return unit))
    (let
      [x (- a f.wlo)]
      [y (- (- b f.wlo) 1)]
      [aw (shr x 6)]
      [bw (shr y 6)]
      [lo-mask (shl -1 (bit-and x 63))]
      [hi-bit (bit-and y 63)]
      [hi-mask
        (if (= hi-bit 63)
          -1
          (- (shl 1 (+ hi-bit 1)) 1))]
      (if (= aw bw)
        (set!
          (array-ref f.bits aw)
          (bit-or (array-ref f.bits aw) (bit-and lo-mask hi-mask)))
        (begin
          (set! (array-ref f.bits aw) (bit-or (array-ref f.bits aw) lo-mask))
          (for [w (iterator.range (+ aw 1) bw)]
            (set! (array-ref f.bits w) -1))
          (set! (array-ref f.bits bw) (bit-or (array-ref f.bits bw) hi-mask)))))))

(define (read! [f : (&mut Facts)] [raw : i64] [width : i64]) : unit
  (let
    [c (- raw f.delta)]
    (if f.bitmap
      (mark! f c (+ c width))
      (reads.push-ref! (&mut f.reads) (Read c (+ c width))))))

;; Capture the current stack depth even before the first eligible store.
;; A rejected or candidate-free frame never needs to search its extents.
(define (address! [f : (&mut Facts)] [raw : i64]) : unit
  (let
    [c (- raw f.delta)]
    (if f.bitmap
      (offsets.push-ref! (&mut f.addresses) c)
      (when (< c f.watermark) (set! f.watermark c)))))

;; Protect every recorded object containing the address, including when a
;; field supplied the address. An unknown address protects the whole suffix.
(define (resolve-addresses! [f : (&mut Facts)]) : unit
  (unsafe
    (let
      [data
        (be_state.compiler-backend-stream-state-view
          (be_state.CompilerBackendStreamState f.stream-address))]
      [start : i64 0]
      [end : i64 0]
      (when
        (> (array-length (deref data).sweep-addr-len-arr) 0)
        (let
          [idx (- f.cursor 1)]
          (set! start (array-ref (deref data).sweep-addr-start-arr idx))
          (set! end (+ start (array-ref (deref data).sweep-addr-len-arr idx)))))
      (for [i (iterator.range 0 f.addresses.len)]
        (let
          [c (array-ref f.addresses.slots i)]
          [found false]
          (for [j (iterator.range start end)]
            (let
              [lo (+ (+ f.hi 8) (array-ref (deref data).sweep-addr-rbp j))]
              [hi (+ lo (array-ref (deref data).sweep-addr-ext j))]
              (when (and (<= lo c) (< c hi)) (set! found true) (mark! f lo hi))))
          (unless found (mark! f c f.whi)))))))

(define (slot? [c : i64] [lo : i64] [hi : i64]) : bool
  (and (>= c lo) (<= c hi) (= (bit-and (- c lo) 7) 0)))

(define (store! [f : (&mut Facts)] [index : i64] [raw : i64]) : unit
  (let
    [c (- raw f.delta)]
    (when
      (or (slot? c f.lo f.hi) (slot? c f.em-lo f.em-hi))
      (stores.push-ref! (&mut f.stores) (Store index c)))))

(define (protected? [f : (& Facts)] [c : i64]) : bool
  (when
    f.bitmap
    (let
      [a (- c f.wlo)]
      [aw (shr a 6)]
      [bit (bit-and a 63)]
      (return
        (or
          (!= (bit-and (array-ref f.bits aw) (shl 255 bit)) 0)
          (and
            (> bit 56)
            (!= (bit-and (array-ref f.bits (+ aw 1)) (shr 255 (- 64 bit))) 0))))))
  (when (>= c f.watermark) (return true))
  (for [r (& f.reads)]
    (when (and (< r.lo (+ c 8)) (< c r.hi)) (return true)))
  false)

;; There is no record input here. Apply the result before RMW can fold a
;; candidate into a read-modify-write instruction.
(define (finish!
  [f : (&mut Facts)]
  [live : (&mut (__tl_dyn-array i64))]
  [_backend-state : be_state.CompilerBackendState]) : unit
  (when
    (and f.active (> f.stores.len 0))
    (when (> f.addresses.len 0) (resolve-addresses! f))
    (let
      [swept : i64 0]
      (for [i (iterator.range 0 f.stores.len)]
        (unless
          (protected? f (array-ref f.stores.slots i).offset)
          (set! (array-ref live (array-ref f.stores.slots i).index) 0)
          (+= swept 1)))
      (cfg
        test
        (when
          (> swept 0)
          (be_state.compiler-backend-metric-add!
            _backend-state
            be_state.compiler-backend-sweep-swept-stores-metric
            swept)
          (be_state.compiler-backend-metric-add!
            _backend-state
            be_state.compiler-backend-sweep-swept-funcs-metric
            1))
        unit)))
  (set! f.active false)
  (set! f.matched false))

(define (extra! [f : (&mut Facts)] [raw : i64]) : unit
  (offsets.push-ref! (&mut f.extra) raw))

(define (memory! [f : (&mut Facts)] [raw : i64] [width : i64] [address? : bool]) : unit
  (if address?
    (address! f raw)
    (read! f raw width))
  (for [i (iterator.range 0 f.extra.len)]
    (let
      [offset (array-ref f.extra.slots i)]
      (if address?
        (address! f offset)
        (read! f offset width))))
  (set! f.extra.len 0))