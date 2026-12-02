(define (probe
  [a : i8]
  [b : i16]
  [c : i32]
  [d : i64]
  [e : u8]
  [f : u16]
  [g : u32]
  [h : u64]
  [ready : bool]
  [mark : char]) : i64
  (let
    [left (+ (cast a : i64) (cast b : i64))]
    [right (+ (cast c : i64) d)]
    (if (and
      ready
      (= mark 'Q')
      (< (+ left right) 0)
      (> (+ (cast e : u64) (cast f : u64) (cast g : u64) h) (cast 0 : u64)))
      0
      1)))