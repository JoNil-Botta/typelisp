;; #10271: 32 nested `let`-bound lambdas, each capturing an outer local; typing
;; them was exponential in the nesting depth.
(define (main) : i64
  (let
    [base : i64 2]
    [f1
      (lambda ([x1 : i64]) : i64
        (let
          [f2
            (lambda ([x2 : i64]) : i64
              (let
                [f3
                  (lambda ([x3 : i64]) : i64
                    (let
                      [f4
                        (lambda ([x4 : i64]) : i64
                          (let
                            [f5
                              (lambda ([x5 : i64]) : i64
                                (let
                                  [f6
                                    (lambda ([x6 : i64]) : i64
                                      (let
                                        [f7
                                          (lambda ([x7 : i64]) : i64
                                            (let
                                              [f8
                                                (lambda ([x8 : i64]) : i64
                                                  (let
                                                    [f9
                                                      (lambda ([x9 : i64]) : i64
                                                        (let
                                                          [f10
                                                            (lambda ([x10 : i64]) : i64
                                                              (let
                                                                [f11
                                                                  (lambda ([x11
                                                                      : i64]) : i64
                                                                    (let
                                                                      [f12
                                                                        (lambda ([x12
                                                                            : i64]) : i64
                                                                          (let
                                                                            [f13
                                                                              (lambda ([x13
                                                                                  : i64]) : i64
                                                                                (let
                                                                                  [f14
                                                                                    (lambda ([x14
                                                                                        : i64]) : i64
                                                                                      (let
                                                                                        [f15
                                                                                          (lambda ([x15
                                                                                              : i64]) : i64
                                                                                            (let
                                                                                              [f16
                                                                                                (lambda ([x16
                                                                                                    : i64]) : i64
                                                                                                  (let
                                                                                                    [f17
                                                                                                      (lambda ([x17
                                                                                                          : i64]) : i64
                                                                                                        (let
                                                                                                          [f18
                                                                                                            (lambda ([x18
                                                                                                                : i64]) : i64
                                                                                                              (let
                                                                                                                [f19
                                                                                                                  (lambda ([x19
                                                                                                                      : i64]) : i64
                                                                                                                    (let
                                                                                                                      [f20
                                                                                                                        (lambda ([x20
                                                                                                                            : i64]) : i64
                                                                                                                          (let
                                                                                                                            [f21
                                                                                                                              (lambda ([x21
                                                                                                                                  : i64]) : i64
                                                                                                                                (let
                                                                                                                                  [f22
                                                                                                                                    (lambda ([x22
                                                                                                                                        : i64]) : i64
                                                                                                                                      (let
                                                                                                                                        [f23
                                                                                                                                          (lambda ([x23
                                                                                                                                              : i64]) : i64
                                                                                                                                            (let
                                                                                                                                              [f24
                                                                                                                                                (lambda ([x24
                                                                                                                                                    : i64]) : i64
                                                                                                                                                  (let
                                                                                                                                                    [f25
                                                                                                                                                      (lambda ([x25
                                                                                                                                                          : i64]) : i64
                                                                                                                                                        (let
                                                                                                                                                          [f26
                                                                                                                                                            (lambda ([x26
                                                                                                                                                                : i64]) : i64
                                                                                                                                                              (let
                                                                                                                                                                [f27
                                                                                                                                                                  (lambda ([x27
                                                                                                                                                                      : i64]) : i64
                                                                                                                                                                    (let
                                                                                                                                                                      [f28
                                                                                                                                                                        (lambda ([x28
                                                                                                                                                                            : i64]) : i64
                                                                                                                                                                          (let
                                                                                                                                                                            [f29
                                                                                                                                                                              (lambda ([x29
                                                                                                                                                                                  : i64]) : i64
                                                                                                                                                                                (let
                                                                                                                                                                                  [f30
                                                                                                                                                                                    (lambda ([x30
                                                                                                                                                                                        : i64]) : i64
                                                                                                                                                                                      (let
                                                                                                                                                                                        [f31
                                                                                                                                                                                          (lambda ([x31
                                                                                                                                                                                              : i64]) : i64
                                                                                                                                                                                            (let
                                                                                                                                                                                              [f32
                                                                                                                                                                                                (lambda ([x32
                                                                                                                                                                                                    : i64]) : i64
                                                                                                                                                                                                  (+
                                                                                                                                                                                                    x32
                                                                                                                                                                                                    base))]
                                                                                                                                                                                              (f32
                                                                                                                                                                                                x31)))]
                                                                                                                                                                                        (f31
                                                                                                                                                                                          x30)))]
                                                                                                                                                                                  (f30
                                                                                                                                                                                    x29)))]
                                                                                                                                                                            (f29
                                                                                                                                                                              x28)))]
                                                                                                                                                                      (f28
                                                                                                                                                                        x27)))]
                                                                                                                                                                (f27
                                                                                                                                                                  x26)))]
                                                                                                                                                          (f26
                                                                                                                                                            x25)))]
                                                                                                                                                    (f25
                                                                                                                                                      x24)))]
                                                                                                                                              (f24
                                                                                                                                                x23)))]
                                                                                                                                        (f23
                                                                                                                                          x22)))]
                                                                                                                                  (f22
                                                                                                                                    x21)))]
                                                                                                                            (f21
                                                                                                                              x20)))]
                                                                                                                      (f20
                                                                                                                        x19)))]
                                                                                                                (f19
                                                                                                                  x18)))]
                                                                                                          (f18
                                                                                                            x17)))]
                                                                                                    (f17
                                                                                                      x16)))]
                                                                                              (f16
                                                                                                x15)))]
                                                                                        (f15
                                                                                          x14)))]
                                                                                  (f14
                                                                                    x13)))]
                                                                            (f13
                                                                              x12)))]
                                                                      (f12 x11)))]
                                                                (f11 x10)))]
                                                          (f10 x9)))]
                                                    (f9 x8)))]
                                              (f8 x7)))]
                                        (f7 x6)))]
                                  (f6 x5)))]
                            (f5 x4)))]
                      (f4 x3)))]
                (f3 x2)))]
          (f2 x1)))]
    (f1 40)))