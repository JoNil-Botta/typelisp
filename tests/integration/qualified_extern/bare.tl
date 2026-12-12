(extern (fetch) : (CFunc non-null (-> (Ptr u8) i64)) (:symbol "tl_callee_first"))

(import right as b)

(define (main) : i64
  (unsafe
    (let
      [p : (Ptr u8) (string-data "")]
      (if (and (= ((fetch) p) 42) (= ((b.fetch) p) 1))
        42
        1))))