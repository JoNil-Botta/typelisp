;; Binary tuple DAG (#9582): x_i = (tuple x_{i-1} x_{i-1}) reaches x_{i-1} along
;; 2^i paths. A zero-sized depth-8 unit DAG sits beside every u8 leaf of a
;; 13-level DAG, so the type has 2^21 paths while the frame stays at 2^13 bytes; an
;; optimizer type compare that walks paths instead of ids exceeds the gate bound.
(define (main) : i64
  (let
    [u0 : unit unit]
    [u1 (tuple u0 u0)]
    [u2 (tuple u1 u1)]
    [u3 (tuple u2 u2)]
    [u4 (tuple u3 u3)]
    [u5 (tuple u4 u4)]
    [u6 (tuple u5 u5)]
    [u7 (tuple u6 u6)]
    [u8 (tuple u7 u7)]
    [x0 (tuple (cast 3 : u8) u8)]
    [x1 (tuple x0 x0)]
    [x2 (tuple x1 x1)]
    [x3 (tuple x2 x2)]
    [x4 (tuple x3 x3)]
    [x5 (tuple x4 x4)]
    [x6 (tuple x5 x5)]
    [x7 (tuple x6 x6)]
    [x8 (tuple x7 x7)]
    [x9 (tuple x8 x8)]
    [x10 (tuple x9 x9)]
    [x11 (tuple x10 x10)]
    [x12 (tuple x11 x11)]
    [x13 (tuple x12 x12)]
    (cast
      (tuple-ref
        (tuple-ref
          (tuple-ref
            (tuple-ref
              (tuple-ref
                (tuple-ref
                  (tuple-ref
                    (tuple-ref
                      (tuple-ref
                        (tuple-ref
                          (tuple-ref
                            (tuple-ref (tuple-ref (tuple-ref x13 0) 0) 0)
                            0)
                          0)
                        0)
                      0)
                    0)
                  0)
                0)
              0)
            0)
          0)
        0)
      : i64)))