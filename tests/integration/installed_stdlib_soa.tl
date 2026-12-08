;# Installed-compiler structure-of-arrays over the embedded stdlib: a generated
;# `stdlib.soa` module grows past its initial capacity, keeps each record's
;# fields together, and exposes contiguous field views.
(import stdlib.soa)

(defstruct Sample
  (value i64)
  (weight f64)
  (flag bool))

(import (soa.soa Sample) as samples)

(define (sample [i : i64]) : Sample
  (Sample (* i 3) (cast i : f64) (= (% i 2) 0)))

(define (main) : i64
  (let
    [table : samples.Soa (samples.new)]
    [index : i64 0]
    [ok : bool true]
    (while (< index 9)
      (samples.push! table (sample index))
      (set! index (+ index 1)))
    (samples.set! table 4 (Sample 40 0.5 false))
    (let
      [values (samples.value-view (& table))]
      (set! ok (and (= (length values) 9) (= (array-ref values 8) 24))))
    (let
      [got : Sample (samples.get (& table) 4)]
      (set! ok (and ok (= got.value 40) (= got.weight 0.5) (not got.flag))))
    (let
      [got : Sample (samples.get (& table) 7)]
      (set! ok (and ok (= got.value 21) (= got.weight 7.0) (not got.flag))))
    (if (and ok (= (samples.len (& table)) 9))
      42
      1)))