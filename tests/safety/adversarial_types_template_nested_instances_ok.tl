;; Templates that call templates instantiate distinct i64 and u8 instances.
(define (ident [comptime T : type] [x : T]) : T
  x)

(define (twice [comptime T : type] [x : T]) : T
  (ident (type T) (ident (type T) x)))

(define (main) : i64
  (+ (twice (type i64) 5) (cast (twice (type u8) (cast 1 : u8)) : i64)))