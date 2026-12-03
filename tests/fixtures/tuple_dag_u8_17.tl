;; Binary tuple DAG (#9582): x_i = (tuple x_{i-1} x_{i-1}) reaches x_{i-1} along
;; 2^i paths. u8 leaves keep the frame at 2^17 bytes while the type is 17 levels
;; deep, so an optimizer type compare that walks paths instead of ids is 2^17.
(define (main) : i64
  (let
    [x0 : u8 0]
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
    [x14 (tuple x13 x13)]
    [x15 (tuple x14 x14)]
    [x16 (tuple x15 x15)]
    [x17 (tuple x16 x16)]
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
                            (tuple-ref
                              (tuple-ref
                                (tuple-ref
                                  (tuple-ref (tuple-ref (tuple-ref x17 0) 0) 0)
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
            0)
          0)
        0)
      : i64)))