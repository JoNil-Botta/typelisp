;; #10991: expression typecheck recursion depth is bounded so deep CTFE-built
;; expression macro expansions fail cleanly instead of overflowing the stack.
(defmacro (deep-expr) : Expr
  (let
    [e : Expr `0]
    [i : i64 0]
    (while (< i 1000)
      (set!
        e
        `(+
          1
          (+
            1
            (+
              1
              (+
                1
                (+
                  1
                  (+
                    1
                    (+
                      1
                      (+
                        1
                        (+
                          1
                          (+
                            1
                            (+
                              1
                              (+
                                1
                                (+
                                  1
                                  (+
                                    1
                                    (+
                                      1
                                      (+
                                        1
                                        (+
                                          1
                                          (+
                                            1
                                            (+
                                              1
                                              (+
                                                1
                                                (+
                                                  1
                                                  (+
                                                    1
                                                    (+
                                                      1
                                                      (+
                                                        1
                                                        (+
                                                          1
                                                          (+
                                                            1
                                                            (+
                                                              1
                                                              (+
                                                                1
                                                                (+
                                                                  1
                                                                  (+
                                                                    1
                                                                    (+
                                                                      1
                                                                      (+
                                                                        1
                                                                        (+
                                                                          1
                                                                          (+
                                                                            1
                                                                            (+
                                                                              1
                                                                              (+
                                                                                1
                                                                                (+
                                                                                  1
                                                                                  (+
                                                                                    1
                                                                                    (+
                                                                                      1
                                                                                      (+
                                                                                        1
                                                                                        ,e)))))))))))))))))))))))))))))))))))))))))
      (+= i 1))
    e))

(define (main) : i64
  (deep-expr))