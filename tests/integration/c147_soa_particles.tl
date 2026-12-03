;; Particle integration in three layouts: an array of records (AoS), manually
;; maintained per-field arrays, and a generated `(soa.soa Particle)`. Each
;; step moves every particle by its velocity; all three must agree exactly.
;; Each layout runs in its own function so a profiler can count it apart.
(import stdlib.soa)

(defstruct Particle
  (px f32)
  (py f32)
  (vx f32)
  (vy f32))

(import (soa.soa Particle) as particle_soa)

(define particle-count : i64
  1001)
(define step-count : i64
  64)

(define (particle [index : i64]) : Particle
  (Particle
    (cast (% index 17) : f32)
    (cast (% index 13) : f32)
    (cast (- (% index 5) 2) : f32)
    (cast (- (% index 7) 3) : f32)))

;; Sum of every position, which is exact in f32 for these small integers.
(define (checksum-view [px : (& a (Slice f32))] [py : (& b (Slice f32))]) : i64
  (let
    [total : i64 0]
    [index : i64 0]
    (while (< index (length px))
      (+= total (cast (+ (array-ref px index) (array-ref py index)) : i64))
      (set! index (+ index 1)))
    total))

(define (run-aos) : i64
  (let
    [particles : (Array Particle 1001) (make-array Particle 1001)]
    [index : i64 0]
    [step : i64 0]
    [total : i64 0]
    (while (< index particle-count)
      (set! (array-ref particles index) (particle index))
      (set! index (+ index 1)))
    (while (< step step-count)
      (set! index 0)
      (while (< index particle-count)
        (let
          [p : Particle (array-ref particles index)]
          (set!
            (array-ref particles index)
            (Particle (+ p.px p.vx) (+ p.py p.vy) p.vx p.vy)))
        (set! index (+ index 1)))
      (set! step (+ step 1)))
    (set! index 0)
    (while (< index particle-count)
      (let
        [p : Particle (array-ref particles index)]
        (+= total (cast (+ p.px p.py) : i64)))
      (set! index (+ index 1)))
    total))

;; Move every particle once through contiguous per-field views. Velocities
;; are only read, but take `&mut` so generated `ViewsMut` fields pass as is.
(define (advance!
  [px : (&mut a (Slice f32))]
  [py : (&mut b (Slice f32))]
  [vx : (&mut c (Slice f32))]
  [vy : (&mut d (Slice f32))]) : unit
  (let
    [count : i64 (length px)]
    ;; One contiguous zip per axis keeps each loop a SIMD map pattern.
    (foreach
      ([i : i64 0 count])
      (set! (array-ref px i) (+ (array-ref px i) (array-ref vx i))))
    (foreach
      ([i : i64 0 (length py)])
      (set! (array-ref py i) (+ (array-ref py i) (array-ref vy i))))))

(define (run-manual-soa) : i64
  (let
    [px : (Array f32 1001) (make-array f32 1001)]
    [py : (Array f32 1001) (make-array f32 1001)]
    [vx : (Array f32 1001) (make-array f32 1001)]
    [vy : (Array f32 1001) (make-array f32 1001)]
    [index : i64 0]
    [step : i64 0]
    (while (< index particle-count)
      (let
        [p : Particle (particle index)]
        (set! (array-ref px index) p.px)
        (set! (array-ref py index) p.py)
        (set! (array-ref vx index) p.vx)
        (set! (array-ref vy index) p.vy))
      (set! index (+ index 1)))
    (while (< step step-count)
      (advance! (&mut px) (&mut py) (&mut vx) (&mut vy))
      (set! step (+ step 1)))
    (checksum-view (& px) (& py))))

(define (run-generated-soa) : i64
  (let
    [particles : particle_soa.Soa (particle_soa.with-capacity particle-count)]
    [index : i64 0]
    [step : i64 0]
    (while (< index particle-count)
      (particle_soa.push! particles (particle index))
      (set! index (+ index 1)))
    (while (< step step-count)
      (let
        [fields : (particle_soa.ViewsMut particles)
          (particle_soa.views-mut (&mut particles))]
        (advance! fields.px fields.py fields.vx fields.vy))
      (set! step (+ step 1)))
    (checksum-view
      (particle_soa.px-view (& particles))
      (particle_soa.py-view (& particles)))))

(define (main) : i64
  (let
    [aos : i64 (run-aos)]
    [manual : i64 (run-manual-soa)]
    [generated : i64 (run-generated-soa)]
    (if (and (= aos manual) (= manual generated))
      42
      1)))