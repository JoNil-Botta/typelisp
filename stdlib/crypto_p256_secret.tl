;# Fixed-work P-256 multiplication. Only the generator route declassifies a point.
(import stdlib.crypto_p256 as p)
(import stdlib.crypto_secret as secret)
(import stdlib.crypto_stack_scrub as scrub)
(import stdlib.iterator)

;: Canonical private scalar with one generation-checked cleanup obligation.
(defstruct PrivateScalar
  (:cleanup close-scalar)
  (scalar secret.SecretNominal (:owned) (:opaque)))

;: Construction, input-validation, storage or invariant failure.
(defenum ScalarError
  (StorageError secret.SecretError)
  (InvalidScalar)
  (InvalidPoint p.P256Error)
  (UnexpectedInfinity))

;: Owns the scalar on successful construction.
(defenum ScalarResult
  (:cleanup close-scalar-result)
  (:must-use)
  (ScalarOk PrivateScalar (:owned))
  (ScalarErr ScalarError))

;: Completion of an exact secret-sink write.
(defenum DeriveStatus
  (:must-use)
  (DeriveOk)
  (DeriveErr ScalarError))

;: A generator multiple with public affine coordinates, or a typed failure.
(defenum ShareResult
  (:must-use)
  (ShareOk p.P256PublicPoint)
  (ShareErr ScalarError))

;: Subtract the group order least-significant byte first. The high bit of the
;: widened difference is the borrow. Admit nonzero and final borrow together.
(unsafe
  (define (canonical? [data : (Ptr u8)]) : bool
    (let
      [order : (Ptr p.P256Modulus)
        (unsafe
          (ptr-cast (ptr-addr-of p.p256-order-modulus) : (Ptr p.P256Modulus)))]
      [borrow : u64 0]
      [bits : u64 0]
      (for [i (iterator.range 0 32)]
        (let
          [byte : u64
            (cast
              (unsafe
                (ptr-read (ptr-offset data (- 31 i))))
              : u64)]
          [limb : u32
            (unsafe
              (array-ref (deref order).limbs (/ i 4)))]
          [order-byte : u64 (bit-and (shr (cast limb : u64) (* 8 (% i 4))) 255)]
          (set! bits (bit-or bits byte))
          (set! borrow (shr (- (- byte order-byte) borrow) 63))))
      (!= (bit-and (secret.nonzero-mask-u64 bits) borrow) (cast 0 : u64)))))

;: Consume one fixed owner and reclaim retired validation frames on every exit.
(define (construct [input : secret.SecretTransferInput]) : ScalarResult
  (let
    [result
      ((lambda ([input : secret.SecretTransferInput]) : ScalarResult
          (match (unsafe
            (secret.transfer-fixed-input
              (secret.SecretTransferInput input.value)
              (secret.Secret32)))
            [(SecretNominalErr error) (ScalarErr (StorageError error))]
            [(SecretNominalOk owner)
              (match (unsafe
                (secret.nominal-read-pointer (& owner) 0 32))
                [(SecretReadErr error)
                  (secret.close-nominal owner)
                  (ScalarErr (StorageError error))]
                [(SecretReadOk data)
                  (if (unsafe
                    (canonical? data))
                    (ScalarOk (PrivateScalar owner))
                    (begin
                      (secret.close-nominal owner)
                      (ScalarErr (InvalidScalar))))])]))
        (secret.SecretTransferInput input.value))]
    (scrub.tree!)
    result))

;: Consume a live, exactly 32-byte fixed secret containing a big-endian scalar.
(defmacro (private-scalar [owner : Expr]) : ScalarResult
  `(construct (secret.SecretTransferInput ,owner)))

;; Twenty 32-byte slots in one SecretBytes allocation. 0..2 and 3..5 are
;; R0 and R1; 6..8 are the complete formula's output, 9..13 its temporaries.
;; 14 is bR, 15 is R (Montgomery one), 16 is ordinary one, 17 inversion
;; state. Slots 18 and 19 hold the unreduced low words and candidate difference.
;: Read a zero-extended little-endian workspace limb.
(defmacro (word [work : Expr] [slot : Expr] [index : Expr]) : u64
  `(cast (ptr-read (ptr-offset ,work (+ (* 8 ,slot) ,index))) : u64))

;: Store the low 32 bits of one workspace limb.
(defmacro (put! [work : Expr] [slot : Expr] [index : Expr] [value : Expr]) : unit
  `(ptr-write! (ptr-offset ,work (+ (* 8 ,slot) ,index)) (cast ,value : u32)))

;: The nine-word input (top, slot 18) is < 2p. Subtract once, including
;: the high word in the final borrow, then select all eight output words.
(unsafe
  (define (reduce! [w : (MutPtr u32)] [out : i64] [top : u64]) : unit
    (unsafe
      (let
        [borrow : u64 0]
        (for [i (iterator.range 0 8)]
          (let
            [difference : u64
              (-
                (-
                  (word w 18 i)
                  (cast (array-ref p.p256-field-modulus.limbs i) : u64))
                borrow)]
            (put! w 19 i difference)
            (set! borrow (shr difference 63))))
        (let
          [keep : u64 (secret.mask-u64 (shr (- top borrow) 63))]
          (for [i (iterator.range 0 8)]
            (put! w out i (secret.select-u64 keep (word w 18 i) (word w 19 i)))))))))

(unsafe
  (define (add! [w : (MutPtr u32)] [out : i64] [a : i64] [b : i64]) : unit
    (unsafe
      (let
        [carry : u64 0]
        (for [i (iterator.range 0 8)]
          (let
            [sum : u64 (+ (+ (word w a i) (word w b i)) carry)]
            (put! w 18 i sum)
            (set! carry (shr sum 32))))
        (reduce! w out carry)))))

(unsafe
  (define (sub! [w : (MutPtr u32)] [out : i64] [a : i64] [b : i64]) : unit
    (unsafe
      (let
        [borrow : u64 0]
        [carry : u64 0]
        (for [i (iterator.range 0 8)]
          (let
            [difference : u64 (- (- (word w a i) (word w b i)) borrow)]
            (put! w out i difference)
            (set! borrow (shr difference 63))))
        (let
          [mask : u64 (secret.mask-u64 borrow)]
          (for [i (iterator.range 0 8)]
            (let
              [sum : u64
                (+
                  (+
                    (word w out i)
                    (bit-and
                      mask
                      (cast (array-ref p.p256-field-modulus.limbs i) : u64)))
                  carry)]
              (put! w out i sum)
              (set! carry (shr sum 32)))))))))

;: Coarsely integrated operand scanning, radix 2^32, p[0] = -1.
;: Each inner sum fits exactly in u64. q is the low word, so the low
;: word of t + qp cancels. Shift one word each round, keeping its high carry.
(unsafe
  (define (mul! [w : (MutPtr u32)] [out : i64] [a : i64] [b : i64]) : unit
    (unsafe
      (let
        [top : u64 0]
        (for [i (iterator.range 0 8)]
          (put! w 18 i 0))
        (for [i (iterator.range 0 8)]
          (let
            [factor : u64 (word w b i)]
            [carry : u64 0]
            (for [j (iterator.range 0 8)]
              (let
                [sum : u64 (+ (+ (word w 18 j) (* (word w a j) factor)) carry)]
                (put! w 18 j sum)
                (set! carry (shr sum 32))))
            (let
              [high : u64 (+ top carry)]
              [q : u64 (word w 18 0)]
              [reduction-carry : u64 q]
              ;; q + q*(2^32 - 1) = q*2^32.
              (for [j (iterator.range 1 8)]
                (let
                  [sum : u64
                    (+
                      (+
                        (word w 18 j)
                        (*
                          q
                          (cast (array-ref p.p256-field-modulus.limbs j) : u64)))
                      reduction-carry)]
                  (put! w 18 (- j 1) sum)
                  (set! reduction-carry (shr sum 32))))
              (let
                [last : u64 (+ high reduction-carry)]
                (put! w 18 7 last)
                (set! top (shr last 32))))))
        (reduce! w out top)))))

;: RCB Algorithm 4, homogeneous coordinates. Output slots are disjoint from inputs.
(unsafe
  (define (complete-add! [w : (MutPtr u32)]) : unit
    (let
      [x1 : i64 0]
      [y1 : i64 1]
      [z1 : i64 2]
      [x2 : i64 3]
      [y2 : i64 4]
      [z2 : i64 5]
      [x3 : i64 6]
      [y3 : i64 7]
      [z3 : i64 8]
      [t0 : i64 9]
      [t1 : i64 10]
      [t2 : i64 11]
      [t3 : i64 12]
      [t4 : i64 13]
      [b : i64 14]
      (unsafe
        (mul! w t0 x1 x2)
        (mul! w t1 y1 y2)
        (mul! w t2 z1 z2)
        (add! w t3 x1 y1)
        (add! w t4 x2 y2)
        (mul! w t3 t3 t4)
        (add! w t4 t0 t1)
        (sub! w t3 t3 t4)
        (add! w t4 y1 z1)
        (add! w x3 y2 z2)
        (mul! w t4 t4 x3)
        (add! w x3 t1 t2)
        (sub! w t4 t4 x3)
        (add! w x3 x1 z1)
        (add! w y3 x2 z2)
        (mul! w x3 x3 y3)
        (add! w y3 t0 t2)
        (sub! w y3 x3 y3)
        (mul! w z3 b t2)
        (sub! w x3 y3 z3)
        (add! w z3 x3 x3)
        (add! w x3 x3 z3)
        (sub! w z3 t1 x3)
        (add! w x3 t1 x3)
        (mul! w y3 b y3)
        (add! w t1 t2 t2)
        (add! w t2 t1 t2)
        (sub! w y3 y3 t2)
        (sub! w y3 y3 t0)
        (add! w t1 y3 y3)
        (add! w y3 t1 y3)
        (add! w t1 t0 t0)
        (add! w t0 t1 t0)
        (sub! w t0 t0 t2)
        (mul! w t1 t4 y3)
        (mul! w t2 t0 y3)
        (mul! w y3 x3 z3)
        (add! w y3 y3 t2)
        (mul! w x3 t3 x3)
        (sub! w x3 x3 t1)
        (mul! w z3 t4 z3)
        (mul! w t1 t3 t0)
        (add! w z3 z3 t1)))))

;: RCB Algorithm 6, homogeneous coordinates. Output slots are disjoint from inputs.
(unsafe
  (define (complete-double! [w : (MutPtr u32)]) : unit
    (let
      [x : i64 0]
      [y : i64 1]
      [z : i64 2]
      [x3 : i64 6]
      [y3 : i64 7]
      [z3 : i64 8]
      [t0 : i64 9]
      [t1 : i64 10]
      [t2 : i64 11]
      [t3 : i64 12]
      [b : i64 14]
      (unsafe
        (mul! w t0 x x)
        (mul! w t1 y y)
        (mul! w t2 z z)
        (mul! w t3 x y)
        (add! w t3 t3 t3)
        (mul! w z3 x z)
        (add! w z3 z3 z3)
        (mul! w y3 b t2)
        (sub! w y3 y3 z3)
        (add! w x3 y3 y3)
        (add! w y3 x3 y3)
        (sub! w x3 t1 y3)
        (add! w y3 t1 y3)
        (mul! w y3 x3 y3)
        (mul! w x3 x3 t3)
        (add! w t3 t2 t2)
        (add! w t2 t2 t3)
        (mul! w z3 b z3)
        (sub! w z3 z3 t2)
        (sub! w z3 z3 t0)
        (add! w t3 z3 z3)
        (add! w z3 z3 t3)
        (add! w t3 t0 t0)
        (add! w t0 t3 t0)
        (sub! w t0 t0 t2)
        (mul! w t0 t0 z3)
        (add! w y3 y3 t0)
        (mul! w t0 y z)
        (add! w t0 t0 t0)
        (mul! w z3 t0 z3)
        (sub! w x3 x3 z3)
        (mul! w z3 t0 t1)
        (add! w z3 z3 z3)
        (add! w z3 z3 z3)))))

(unsafe
  (define (exchange! [w : (MutPtr u32)] [mask : u64]) : unit
    (unsafe
      (for [i (iterator.range 0 24)]
        (let
          [left : u64 (word w 0 i)]
          [right : u64 (word w 3 i)]
          (put! w 0 i (secret.select-u64 mask right left))
          (put! w 3 i (secret.select-u64 mask left right)))))))

(unsafe
  (define (ladder! [w : (MutPtr u32)] [scalar : (Ptr u8)]) : unit
    (unsafe
      (for [i (iterator.range 0 256)]
        (let
          [byte : u64 (cast (ptr-read (ptr-offset scalar (/ i 8))) : u64)]
          [mask : u64 (secret.mask-u64 (shr byte (- 7 (% i 8))))]
          (exchange! w mask)
          (complete-add! w)
          (for [j (iterator.range 0 24)]
            (put! w 3 j (word w 6 j)))
          (complete-double! w)
          (for [j (iterator.range 0 24)]
            (put! w 0 j (word w 6 j)))
          (exchange! w mask))))))

;: Left-to-right exponentiation by the public constant p-2. The only
;: conditional multiply depends solely on the public exponent bit.
(unsafe
  (define (invert-z! [w : (MutPtr u32)]) : unit
    (unsafe
      (for [i (iterator.range 0 8)]
        (put! w 17 i (word w 15 i)))
      (for [i (iterator.range 0 256)]
        (let
          [bit : i64 (- 255 i)]
          [limb : u32 (array-ref p.p256-field-modulus.limbs (/ bit 32))]
          (when (< bit 32) (set! limb (- limb (cast 2 : u32))))
          (mul! w 17 17 17)
          (when
            (!= (bit-and (shr limb (% bit 32)) (cast 1 : u32)) (cast 0 : u32))
            (mul! w 17 17 2)))))))

;: The caller owns a fresh zeroed workspace. Initialize R0 = O, R1 = Q.
;: Check Z only after affine recovery, before writing any result.
(unsafe
  (define (multiply!
    [w : (MutPtr u32)]
    [scalar : (Ptr u8)]
    [point : (& p.P256PublicPoint)]
    [both : bool]) : bool
    (unsafe
      (for [i (iterator.range 0 8)]
        (put! w 1 i (array-ref p.p256-field-one-limbs i))
        (put! w 3 i (array-ref point.x.limbs i))
        (put! w 4 i (array-ref point.y.limbs i))
        (put! w 5 i (array-ref p.p256-field-one-limbs i))
        (put! w 14 i (array-ref p.p256-b-limbs i))
        (put! w 15 i (array-ref p.p256-field-one-limbs i)))
      (put! w 16 0 1)
      (ladder! w scalar)
      (invert-z! w)
      (mul! w 0 0 17)
      (if both
        (mul! w 1 1 17)
        (mul! w 0 0 16))
      (let
        [bits : u64 0]
        (for [i (iterator.range 0 8)]
          (set! bits (bit-or bits (word w 2 i))))
        (!= (secret.nonzero-mask-u64 bits) (cast 0 : u64))))))

;: Derive the public generator multiple, suitable for public-point-to-bytes.
(define (generator-share [key : (& PrivateScalar)]) : ShareResult
  (let
    [result
      ((lambda ([key : (& PrivateScalar)]) : ShareResult
          (let
            [data
              (match (unsafe
                (secret.nominal-read-pointer (& key.scalar) 0 32))
                [(SecretReadErr error) (return (ShareErr (StorageError error)))]
                [(SecretReadOk ptr) ptr])]
            (match (secret.bytes-new 640)
              [(SecretBytesErr error) (ShareErr (StorageError error))]
              [(SecretBytesOk owned)
                (with
                  ([workspace owned secret.close-bytes])
                  (let
                    [w
                      (match (unsafe
                        (secret.bytes-write-pointer (&mut workspace) 0 640))
                        [(SecretWriteErr error)
                          (return (ShareErr (StorageError error)))]
                        [(SecretWriteOk raw)
                          (unsafe
                            (ptr-cast raw : (MutPtr u32)))])]
                    [point : p.P256PublicPoint
                      (p.P256PublicPoint
                        (p.P256Field p.p256-gx-limbs)
                        (p.P256Field p.p256-gy-limbs))]
                    (unless
                      (unsafe
                        (multiply! w data (& point) true))
                      (return (ShareErr (UnexpectedInfinity))))
                    ;; Only a generator multiple can cross this declassification boundary.
                    (for [i (iterator.range 0 8)]
                      (set!
                        (array-ref point.x.limbs i)
                        (unsafe
                          (cast (word w 0 i) : u32)))
                      (set!
                        (array-ref point.y.limbs i)
                        (unsafe
                          (cast (word w 1 i) : u32))))
                    (ShareOk point)))])))
        key)]
    (scrub.tree!)
    result))

;: Validate a SEC1 peer, then write its multiplied affine x to a live Secret32.
(define (peer-x!
  [key : (& PrivateScalar)]
  [encoded : (& bytes)]
  [sink : (&mut secret.SecretFixed)]) : DeriveStatus
  (let
    [result
      ((lambda ([key : (& PrivateScalar)]
          [encoded : (& bytes)]
          [sink : (&mut secret.SecretFixed)]) : DeriveStatus
          (let
            [point
              (match (p.public-point-parse encoded)
                [(ErrP256PublicPoint error)
                  (return (DeriveErr (InvalidPoint error)))]
                [(OkP256PublicPoint parsed) parsed])]
            [output
              (match (unsafe
                (secret.fixed-write-pointer sink 0 32))
                [(SecretWriteErr error)
                  (return (DeriveErr (StorageError error)))]
                [(SecretWriteOk ptr) ptr])]
            [capacity : i64
              (unsafe
                (secret.live-capacity
                  sink.handle.storage
                  sink.handle.generation))]
            (when
              (!= capacity 32)
              (return
                (DeriveErr
                  (StorageError (secret.SecretLengthMismatch 32 capacity)))))
            (let
              [data
                (match (unsafe
                  (secret.nominal-read-pointer (& key.scalar) 0 32))
                  [(SecretReadErr error)
                    (return (DeriveErr (StorageError error)))]
                  [(SecretReadOk ptr) ptr])]
              (match (secret.bytes-new 640)
                [(SecretBytesErr error) (DeriveErr (StorageError error))]
                [(SecretBytesOk owned)
                  (with
                    ([workspace owned secret.close-bytes])
                    (let
                      [w
                        (match (unsafe
                          (secret.bytes-write-pointer (&mut workspace) 0 640))
                          [(SecretWriteErr error)
                            (return (DeriveErr (StorageError error)))]
                          [(SecretWriteOk raw)
                            (unsafe
                              (ptr-cast raw : (MutPtr u32)))])]
                      (unless
                        (unsafe
                          (multiply! w data (& point) false))
                        (return (DeriveErr (UnexpectedInfinity))))
                      (for [i (iterator.range 0 32)]
                        (unsafe
                          (ptr-write!
                            (ptr-offset output (- 31 i))
                            (cast (shr (word w 0 (/ i 4)) (* 8 (% i 4))) : u8))))
                      (DeriveOk)))]))))
        key
        encoded
        sink)]
    (scrub.tree!)
    result))