(import helper)

(define (main) : i64
  (helper.probe
    (cast -7 : i8)
    (cast -301 : i16)
    (cast -72001 : i32)
    -10000000301
    (cast 239 : u8)
    (cast 65001 : u16)
    (cast 4000000007 : u32)
    (cast -446744073709551615 : u64)
    true
    'Q'))